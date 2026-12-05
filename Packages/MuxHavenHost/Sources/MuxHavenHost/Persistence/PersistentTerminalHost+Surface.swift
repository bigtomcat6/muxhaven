import Foundation
import MuxHavenCore

/// Durable catalogue ownership for conversation surfaces. The conversation client and its
/// lease live in `LocalTerminalHost`; this layer keeps the record identity, tabs and
/// recovery metadata. Transcript content never enters these records.
extension PersistentTerminalHost {
    public func createConversation(_ request: OpenCodeConversationRequest) async throws -> TerminalSession {
        try await createConversation(request, operationID: UUID())
    }

    public func createConversation(_ request: OpenCodeConversationRequest, operationID: UUID) async throws -> TerminalSession {
        guard request.pinnedServiceGeneration == nil else { throw HostLifecycleIssue.wrongOwner }
        return try await createConversation(request, operationID: operationID, service: nil, agentChildMain: nil)
    }

    public func createPinnedAutomationDraft(in directory: String, service: OpenCodeAutomationService,
                                            operationID: UUID) async throws -> TerminalSession {
        guard service.hostID == hostID, service.hostGeneration == generation,
              service.supportsAutomations else { throw HostLifecycleIssue.wrongOwner }
        guard await runtimeInfo()?.supportsPinnedAutomationDraft == true else { throw HostLifecycleIssue.unsupported }
        guard !stopped else { throw HostLifecycleIssue.unavailable }
        return try await createConversation(.init(workingDirectory: directory,
            pinnedServiceGeneration: service.serviceGeneration), operationID: operationID,
            service: service, agentChildMain: nil)
    }

    func createConversation(_ request: OpenCodeConversationRequest, operationID: UUID,
                            service: OpenCodeAutomationService?,
                            agentChildMain: SessionRecordID?) async throws -> TerminalSession {
        guard allowsSurfaceOperations else { throw HostLifecycleIssue.unsupported }
        guard agentChildMain == nil || policy != nil else { throw HostLifecycleIssue.unsupported }
        guard !stopped else { throw HostLifecycleIssue.unavailable }
        if let previous = conversationCreateOperations[operationID] {
            guard previous.request == request, previous.agentChildMain == agentChildMain else {
                throw HostLifecycleIssue.staleReview
            }
            let result = try await previous.task.value
            if let policy {
                guard await local.surfaceSession(result.id)?.process.isLive == true else { throw HostLifecycleIssue.targetOutcomeUnknown }
                let ticket = try await local.conversationServiceTicket(result.id)
                guard ticket.hostGeneration == policy.reference.generation else { throw HostLifecycleIssue.wrongOwner }
            }
            return result
        }
        guard createOperations[operationID] == nil, operations[operationID] == nil else { throw HostLifecycleIssue.staleReview }
        guard conversationCreateOperations.count < 2_048 else { throw TerminalHostError.tooManyTerminals }
        let task = Task { try await self.performConversationCreate(
            request, operationID: operationID, service: service, agentChildMain: agentChildMain) }
        conversationCreateOperations[operationID] = (request, agentChildMain, task)
        do {
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            // Managed retries consult both durable start fences. They may repair
            // acknowledged publication, but can never dispatch another unknown
            // lifetime. Unmanaged failures retain their original join result.
            if policy != nil { conversationCreateOperations.removeValue(forKey: operationID) }
            throw error
        }
    }

    private func performConversationCreate(_ request: OpenCodeConversationRequest, operationID: UUID,
                                           service: OpenCodeAutomationService?,
                                           agentChildMain: SessionRecordID?) async throws -> TerminalSession {
        observeIfNeeded()
        guard !stopped else { throw HostFailureDiagnostics.notRunning("createConversation.stopped", generation: generation, stopped: stopped) }
        if let policy {
            return try await createManagedConversation(
                request, operationID: operationID, policy: policy,
                service: service, agentChildMain: agentChildMain)
        }
        let agentChild = agentChildMain != nil
        let intent = TerminalSession(
            title: "OpenCode",
            workingDirectory: request.workingDirectory,
            harness: .opencode,
            openCodeConfiguration: request.configuration,
            metadata: request.metadata,
            surface: .conversation,
            openCodeConversationTabs: [],
            openCodeConversationSelected: nil
        )
        let created = try await local.createConversation(
            request, id: intent.id, pinned: request.pinnedServiceGeneration,
            agentChild: agentChild)
        // The last suspension is over. A cancelled create or a stopped owner must not
        // store or publish a running record; roll the provisional surface back by
        // releasing its lease (never End).
        guard !stopped, !Task.isCancelled else {
            await local.discardConversation(created.id)
            if Task.isCancelled { throw CancellationError() }
            throw HostFailureDiagnostics.notRunning("createConversation.stoppedAfterCreate", terminal: created.id, generation: generation, stopped: stopped)
        }
        do {
            return try retainConversation(
                created, recordID: SessionRecordID(), previous: intent, revision: 0,
                resume: created.openCodeResume
            )
        } catch {
            await discardConversation(created.id)
            throw error
        }
    }

    private func createManagedConversation(_ request: OpenCodeConversationRequest, operationID: UUID,
                                            policy: ManagedHostPolicy, service: OpenCodeAutomationService?,
                                            agentChildMain: SessionRecordID?) async throws -> TerminalSession {
        let agentChild = agentChildMain != nil
        // HostRuntime's service authorization generation must be the executing
        // managed generation. Refuse before even catalogue/directory intent if
        // startup wired two different identities; never rewrite a service ticket.
        guard try await local.serviceHostGeneration() == policy.reference.generation,
              policy.reference.generation == generation,
              policy.reference.hostID == hostID else { throw HostLifecycleIssue.invalidRuntime }
        let intent = try SessionStore.operationIntent(for: request, agentChildMain: agentChildMain)
        if let existing = try store.operation(id: operationID) {
            guard existing.intent == intent else { throw HostLifecycleIssue.staleReview }
            guard existing.state == .started else { throw HostLifecycleIssue.targetOutcomeUnknown }
            guard try !store.unresolvedConversationStops().contains(where: { $0.allocationID == operationID }) else {
                throw HostLifecycleIssue.targetOutcomeUnknown
            }
            // Catalogue acknowledgement may precede directory acknowledgement at
            // a crash. Repair with its original owner, never this process's UUID.
            guard let acknowledgement = try store.conversationCreateAcknowledgement(id: operationID, request: request,
                                                                                    agentChildMain: agentChildMain),
                  acknowledgement.terminalID == existing.terminalID,
                  acknowledgement.host.hostID == hostID else { throw HostLifecycleIssue.targetOutcomeUnknown }
            guard let allocation = try await policy.allocation(id: operationID),
                  allocation.allocation.id == operationID, allocation.allocation.build == policy.build,
                  allocation.allocation.recordID == existing.recordID,
                  allocation.allocation.terminalID == existing.terminalID else { throw HostLifecycleIssue.targetOutcomeUnknown }
            switch allocation.outcome {
            case .started(let original):
                guard original == acknowledgement else { throw HostLifecycleIssue.targetOutcomeUnknown }
            case .unknown, nil:
                try await policy.recordStarted(operationID: operationID, terminalID: existing.terminalID,
                                               reference: acknowledgement.host)
            case .ended:
                throw HostLifecycleIssue.targetOutcomeUnknown
            }
            try await policy.commitCreate(recordID: existing.recordID, terminalID: existing.terminalID, operationID: operationID)
            guard let route = try await policy.route(recordID: existing.recordID),
                  route.recordID == existing.recordID, route.current == acknowledgement,
                  route.revision == 1 else { throw HostLifecycleIssue.unavailable }
            // Historical evidence repairs routing, not a live projection. Only
            // the current Local owner and its exact registry commitment can do so.
            guard acknowledgement.host == policy.reference,
                  await local.surfaceSession(existing.terminalID)?.process.isLive == true else {
                throw HostLifecycleIssue.targetOutcomeUnknown
            }
            let ticket = try await local.conversationServiceTicket(existing.terminalID)
            guard ticket.hostGeneration == acknowledgement.host.generation,
                  ticket.launch.terminalID == existing.terminalID,
                  !stopped, !Task.isCancelled else { throw HostLifecycleIssue.targetOutcomeUnknown }
            let record = try store.publishConversationCreate(id: operationID, request: request,
                currentRoute: route, agentChildMain: agentChildMain)
            pendingInitialPublication.remove(existing.terminalID)
            known[record.terminal.id] = record
            publish()
            return record.terminal
        }
        guard try await policy.allocation(id: operationID) == nil else { throw HostLifecycleIssue.targetOutcomeUnknown }
        let prepared = try await local.prepareConversation(request, agentChild: agentChild)
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        let recordID = SessionRecordID(), terminalID = TerminalSessionID()
        // The scoped create's authority is the exact owner, not the active build.
        let allocation: HostAllocation
        if let service {
            allocation = try await policy.reserveCreate(recordID: recordID, terminalID: terminalID,
                operationID: operationID, surface: .conversation,
                pinnedOwner: .init(hostID: service.hostID, generation: service.hostGeneration))
            do {
                _ = try store.beginConversationCreate(id: operationID, recordID: recordID,
                    terminalID: terminalID, request: request, agentChildMain: agentChildMain)
            } catch {
                try await policy.abortConversationCreateBeforeStart(allocation)
                throw error
            }
        } else {
            _ = try store.beginConversationCreate(id: operationID, recordID: recordID,
                terminalID: terminalID, request: request, agentChildMain: agentChildMain)
            allocation = try await policy.reserveCreate(recordID: recordID, terminalID: terminalID,
                                                         operationID: operationID, surface: .conversation)
        }
        do {
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
        } catch {
            try await policy.abortConversationCreateBeforeStart(allocation)
            try store.recordOperationOutcome(id: operationID, state: .ended, session: nil)
            pendingInitialPublication.remove(terminalID)
            throw error
        }
        guard case .execute = try store.admitConversationCreateStart(id: operationID, request: request,
                                                                    agentChildMain: agentChildMain) else {
            throw HostLifecycleIssue.targetOutcomeUnknown
        }
        // Both durable start fences precede the first external acquisition. Any
        // uncertain result is retained and never authorizes a second dispatch.
        try await policy.recordUnknown(operationID: operationID)
        try Task.checkCancellation()
        pendingInitialPublication.insert(terminalID)
        let created = try await local.createConversation(
            request, id: terminalID, pinned: request.pinnedServiceGeneration,
            prepared: prepared, agentChild: agentChild)
        let restoration = try await liveConversationRestoration(created)
        try store.recordConversationCreateStarted(id: operationID, request: request, session: created,
            owner: policy.reference, restoration: restoration, agentChildMain: agentChildMain)
        try await policy.recordStarted(operationID: operationID, terminalID: terminalID, reference: policy.reference)
        if let barrier = managedInitialPublicationBarrier { await barrier() }
        if stopped || Task.isCancelled {
            try await discardManagedConversation(created, allocation: allocation, policy: policy)
            throw CancellationError()
        }
        try await policy.commitCreate(recordID: recordID, terminalID: terminalID, operationID: operationID)
        guard let route = try await policy.route(recordID: recordID) else { throw HostLifecycleIssue.unavailable }
        _ = try await local.conversationServiceTicket(terminalID)
        let record = try store.publishConversationCreate(id: operationID, request: request,
            currentRoute: route, agentChildMain: agentChildMain)
        pendingInitialPublication.remove(terminalID)
        known[terminalID] = record
        publish()
        return record.terminal
    }

    func discardManagedConversation(_ created: TerminalSession, allocation: HostAllocation,
                                              policy: ManagedHostPolicy) async throws {
        let ticket = try await local.conversationServiceTicket(created.id)
        let identity = HostConversationStopIdentity(recordID: allocation.recordID, allocationID: allocation.id,
            operationID: allocation.id, terminal: .init(host: policy.reference, terminalID: created.id),
            ticket: ticket, purpose: .provisionalDiscard)
        try store.recordConversationStopIntent(identity)
        let receipt = try await local.stopConversation(identity)
        try store.recordAttemptCleanup(recordID: allocation.recordID, terminalID: created.id,
                                       host: policy.reference, state: .confirmed)
        try store.recordConversationStop(receipt, cleanupConfirmed: true)
        // Stop is already positively observed. Persist ended before the separate
        // directory release so a crash in that gap cannot publish this lifetime.
        try store.recordOperationOutcome(id: allocation.id, state: .ended, session: nil)
        try await policy.recordConversationStop(receipt, cleanupConfirmed: true)
        pendingInitialPublication.remove(created.id)
    }

    func liveConversationRestoration(_ session: TerminalSession) async throws -> HostConversationRestoration {
        guard var launch = await local.openCodeLaunchContext(session.id) else { throw HostLifecycleIssue.recoveryUnavailable }
        launch.bridgeID = nil
        return try HostConversationRestoration(launch: launch, configuration: session.openCodeConfiguration,
            tabs: session.openCodeConversationTabs ?? [], selected: session.openCodeConversationSelected)
    }

    public func attachConversation(_ id: TerminalSessionID) async throws -> OpenCodeConversationAttachment {
        try await requireManagedOwner(for: id)
        return try await local.attachConversation(id)
    }

    public func performConversationAction(_ id: TerminalSessionID, attachmentID: UUID,
                                          requestSequence: UInt64, action: OpenCodeConversationAction) async throws {
        try await requireManagedOwner(for: id)
        // Only the conversation actor can admit a fresh, live attachment send.
        // Non-send actions keep their existing direct path.
        if case .send = action, let record = try store.record(terminalID: id),
           let member = try store.agentMember(recordID: record.id), member.role == .child {
            try await local.performConversationAction(id, attachmentID: attachmentID,
                requestSequence: requestSequence, action: action) { [store, agentNow] in
                try store.setAgentTakeover(childID: member.recordID, mainID: member.mainID,
                                           takeover: true, at: agentNow())
            }
            return
        }
        try await local.performConversationAction(
            id, attachmentID: attachmentID, requestSequence: requestSequence, action: action
        )
    }

    public func conversationToolDetail(_ id: TerminalSessionID, session: HarnessSessionID,
                                       messageID: String, toolID: String) async throws -> OpenCodeToolDetail {
        try await requireManagedOwner(for: id)
        return try await local.conversationToolDetail(id, session: session, messageID: messageID, toolID: toolID)
    }

    public func loadOlderConversation(_ id: TerminalSessionID, session: HarnessSessionID) async throws {
        try await requireManagedOwner(for: id)
        try await local.loadOlderConversation(id, session: session)
    }

    public func conversationFiles(_ id: TerminalSessionID, query: String) async throws -> [String] {
        try await requireManagedOwner(for: id)
        return try await local.conversationFiles(id, query: query)
    }

    /// Replaces the record's OpenCode surface on one core generation. The source remains
    /// durable and reporting until every replacement step succeeds; exactly one catalogue
    /// commit then moves the same record ID to the new terminal lifetime.
    public func switchSurface(_ id: TerminalSessionID, to target: OpenCodeSurface,
                              operationID: UUID, draft: String?) async throws -> TerminalSession {
        guard allowsSurfaceOperations else { throw HostLifecycleIssue.unsupported }
        observeIfNeeded()
        pruneOperations()
        let request = HostOperationRequest.switchSurface(terminalID: id, target: target, draft: draft)
        if let operation = operations[operationID] {
            if let known = operationRequests[operationID] {
                guard known == request else {
                    throw TerminalHostError.launchFailed("This operation ID is already in use for another request")
                }
            } else {
                // A catalogue-read reconciliation owns this exact retained
                // operation. Validate the caller against the same durable request
                // before joining; it never authorizes a second switch.
                guard let retained = try? store.surfaceReplacementAttempt(operationID) else {
                    throw HostLifecycleIssue.staleReview
                }
                let binding = retained.request
                guard binding.source.current.terminalID == id,
                      binding.destination == target,
                      binding.requestFingerprint == (try SessionStore.surfaceRequestFingerprint(
                        operationID: operationID, destination: target,
                        restoration: binding.sourceContext.restoration, draft: draft)) else {
                    throw HostLifecycleIssue.staleReview
                }
            }
            return try await operation.value
        }
        guard !stopped else { throw HostFailureDiagnostics.notRunning("switchSurface.stopped", request: operationID, terminal: id, generation: generation, stopped: stopped) }
        let retained = try policy == nil ? nil : store.surfaceReplacementAttempt(operationID)
        if let retained {
            let binding = retained.request
            guard binding.source.current.terminalID == id, binding.destination == target,
                  binding.requestFingerprint == (try SessionStore.surfaceRequestFingerprint(operationID: operationID,
                    destination: target, restoration: binding.sourceContext.restoration, draft: draft)) else {
                throw HostLifecycleIssue.staleReview
            }
        }
        let candidate: RetainedSession?
        if let retained { candidate = try store.record(id: retained.request.source.recordID) }
        else { candidate = try store.record(terminalID: id) ?? known[id] }
        guard let record = candidate else {
            throw HostFailureDiagnostics.notRunning("switchSurface.recordMissing", request: operationID, terminal: id, generation: generation)
        }
        guard retained != nil || (record.terminal.process.isLive &&
              (record.terminal.harness == .opencode || record.terminal.activity?.harness == .opencode)) else {
            throw HostFailureDiagnostics.notRunning("switchSurface.sourceNotLiveOpenCode", request: operationID, terminal: id, generation: generation, state: record.terminal.process)
        }
        let current: OpenCodeSurface = record.terminal.surface == .conversation ? .conversation : .tui
        guard retained != nil || target != current else {
            throw TerminalHostError.launchFailed("The requested OpenCode surface is already selected")
        }
        guard !recovering.contains(record.id), !endingRecords.contains(record.id),
              switchOperations[record.id] == nil else {
            throw TerminalHostError.stillRunning
        }
        guard operations.count < 2_048 else { throw TerminalHostError.tooManyTerminals }
        if let draft, draft.utf8.count > 65_536 {
            throw TerminalHostError.launchFailed("The draft exceeds the terminal input limit")
        }
        // Claim before the first suspension. The task and both exclusion maps exist
        // before End, shutdown or another switch can inspect this record.
        recovering.insert(record.id)
        let task = Task { [self] in
            if let retained, let policy {
                return try await repairManagedSurfaceReplacement(retained.request, policy: policy)
            }
            return try await self.performSurfaceSwitch(
                recordID: record.id, sourceID: id, target: target,
                operationID: operationID, draft: draft
            )
        }
        operations[operationID] = task
        operationDates[operationID] = Date()
        operationRecords[operationID] = record.id
        operationRequests[operationID] = request
        switchOperations[record.id] = operationID
        switchContexts[operationID] = (record.id, id)
        defer {
            recovering.remove(record.id)
            if switchOperations[record.id] == operationID {
                switchOperations.removeValue(forKey: record.id)
            }
            // The source-id alias exists only while this public switch owns the record.
            // A later End for an old lifetime must resolve through the catalogue alone.
            switchContexts.removeValue(forKey: operationID)
        }
        do {
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        }
        catch {
            if policy != nil { operations.removeValue(forKey: operationID) }
            throw error
        }
    }

    private func performSurfaceSwitch(recordID: SessionRecordID, sourceID: TerminalSessionID,
                                      target: OpenCodeSurface, operationID: UUID,
                                      draft: String?) async throws -> TerminalSession {
        if let policy {
            let request = try await reserveManagedSurfaceReplacement(recordID: recordID, sourceID: sourceID,
                target: target, operationID: operationID, draft: draft, policy: policy)
            managedSurfaceRequests[operationID] = request
            pendingInitialPublication.insert(request.replacementID)
        }
        let replacementID = managedSurfaceRequests[operationID]?.replacementID ?? TerminalSessionID()
        defer { local.endSwitchMessagingReservation(operationID) }
        do {
            // A peer dispatch owns the gate from its decision through the POST.
            // Refuse here instead of creating a replacement view under it.
            guard await local.stageExecutionSwitch(operationID, source: sourceID,
                                                   replacement: replacementID) else {
                throw TerminalHostError.stillRunning
            }
            switch target {
            case .tui:
                return try await switchToTUI(recordID: recordID, sourceID: sourceID,
                                             replacementID: replacementID, operationID: operationID, draft: draft)
            case .conversation:
                return try await switchToConversation(recordID: recordID, sourceID: sourceID,
                                                      replacementID: replacementID, operationID: operationID)
            }
        } catch {
            if let request = managedSurfaceRequests[operationID], let policy {
                try await abortManagedSurfaceReplacement(request, policy: policy)
            } else {
                await local.settleExecutionSwitch(operationID, recipient: sourceID)
            }
            throw error
        }
    }

    /// Each preparation await is followed by the same exact statement: this switch still
    /// owns the record and the source lifetime still names the live terminal.
    private func validateSwitchFence(_ recordID: SessionRecordID, _ sourceID: TerminalSessionID,
                                     _ operationID: UUID) async throws {
        try Task.checkCancellation()
        guard !stopped, switchOperations[recordID] == operationID else { throw CancellationError() }
        guard let durable = try store.record(id: recordID), durable.terminal.id == sourceID,
              durable.terminal.process.isLive else { throw HostFailureDiagnostics.notRunning("validateSwitchFence.durable", request: operationID, terminal: sourceID, generation: generation) }
        let live = await local.surfaceSession(sourceID)
        guard live?.process.isLive == true else { throw HostFailureDiagnostics.notRunning("validateSwitchFence.live", request: operationID, terminal: sourceID, generation: generation, state: live?.process) }
    }

    private func switchToTUI(recordID: SessionRecordID, sourceID: TerminalSessionID,
                             replacementID: TerminalSessionID, operationID: UUID, draft: String?) async throws -> TerminalSession {
        guard try store.agentChildMain(recordID) == nil else {
            // A managed child is not a peer and its shared TUI generation must
            // not receive a messaging credential or the launch-scoped skill.
            throw TerminalHostError.launchFailed("Managed agent children stay on their Host-owned conversation surface")
        }
        guard let source = try store.record(id: recordID), source.terminal.id == sourceID,
              source.terminal.process.isLive, source.terminal.surface == .conversation else {
            throw HostFailureDiagnostics.notRunning("switchToTUI.source", request: operationID, terminal: sourceID, generation: generation)
        }
        guard let selected = source.terminal.openCodeConversationSelected
                ?? source.terminal.openCodeResume?.sessionID else {
            throw TerminalHostError.launchFailed("Choose an OpenCode conversation before switching")
        }
        guard let launch = await local.openCodeLaunchContext(sourceID) else {
            throw TerminalHostError.launchFailed("The OpenCode conversation launch context is unavailable")
        }
        guard let generationID = await local.serviceGeneration(sourceID) else {
            throw HostFailureDiagnostics.notRunning("switchToTUI.serviceGeneration", request: operationID, terminal: sourceID, generation: generation)
        }
        guard await local.reserveSwitchRoot(selected, generation: generationID, operation: operationID) else {
            throw TerminalHostError.stillRunning
        }
        try await validateSwitchFence(recordID, sourceID, operationID)

        var spec = TerminalLaunchSpec.loginShell(workingDirectory: launch.workingDirectory)
        spec.title = source.terminal.title
        spec.harness = .opencode
        spec.openCodeConfiguration = source.terminal.openCodeConfiguration
        spec.directHarnessStartup = true
        spec.workingDirectory = launch.workingDirectory
        spec.environment = launch.environment
        // Preserve the launch-scoped CLI plugin/tab configuration across a surface
        // switch; the bridge overlay replaces plugins but not the tab layout.
        if let cli = await local.baseCLIConfiguration, !cli.isEmpty {
            spec.environment["OPENCODE_CLI_CONFIG_CONTENT"] = cli
        }
        // Preserve a saved absence instead of inheriting the Host's storage selectors.
        for key in ["XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME"] {
            spec.environment[key] = launch.environment[key] ?? ""
        }
        spec.environment["MUXHAVEN_OPENCODE_RECOVERY_PROFILE"] = (launch.profile ?? .v1).rawValue
        if launch.profile?.isV2 == true, let version = launch.reportedVersion {
            spec.environment["MUXHAVEN_OPENCODE_RECOVERY_VERSION"] = version
        }
        spec.startup = HarnessStartup(harness: .opencode, resumeSessionID: selected)

        var provisional: TerminalSession?
        var committed = false
        do {
            try await beginManagedSurfaceStart(operationID)
            let created = try await local.create(spec, id: replacementID, pinned: generationID)
            provisional = created
            try await validateSwitchFence(recordID, sourceID, operationID)
            try await local.waitForOpenCodeReport(replacementID, timeout: .seconds(15))
            try await validateSwitchFence(recordID, sourceID, operationID)
            // A selected tab with its own completed result can be adopted only after the
            // replacement proves that exact binding. A different selected root has no
            // result to carry, and its tab can be opened through the public TUI API.
            let hasSelectedResult = await local.surfaceResultSession(sourceID) == selected
            if hasSelectedResult {
                try await local.waitForOpenCodeSelection(replacementID, selected: selected, timeout: .seconds(15))
                try await validateSwitchFence(recordID, sourceID, operationID)
            }
            let adoption = await local.adoptSurfaceHistory(
                from: sourceID, into: replacementID, generation: generationID, selected: selected
            )
            guard adoption != .rejected else {
                throw TerminalHostError.launchFailed(
                    "The previous OpenCode result could not be carried across the switch"
                )
            }
            // Tabs are part of the surface's durable selection. A replacement that
            // cannot restore every intended tab, or cannot select the intended one,
            // must not be committed: the source remains the record's surface.
            try await prepareSurfaceTabs(
                replacementID,
                desired: source.terminal.openCodeConversationTabs ?? [selected],
                selected: selected,
                recordID: recordID, sourceID: sourceID, operationID: operationID
            )
            if let draft, !draft.isEmpty {
                try await local.pasteDraft(draft, into: replacementID)
            }
            try await validateSwitchFence(recordID, sourceID, operationID)
            guard let latest = await local.surfaceSession(replacementID), latest.process.isLive else {
                throw HostFailureDiagnostics.notRunning("switchToTUI.replacementNotLive", request: operationID, terminal: replacementID, generation: generation)
            }
            try await validateSwitchFence(recordID, sourceID, operationID)
            guard let latestSource = try store.record(id: recordID),
                  latestSource.terminal.id == sourceID,
                   latestSource.terminal.process.isLive else { throw HostFailureDiagnostics.notRunning("switchToTUI.sourceBeforeCommit", request: operationID, terminal: sourceID, generation: generation) }
            let committedSession = try await commitSurfaceSwitch(
                created: latest, source: latestSource, target: .tui, operationID: operationID
            )
            committed = true
            if policy != nil { return committedSession }
            // Release the old conversation lease only after the record points at the
            // replacement. This is never the End path: no core interrupt is sent.
            if await local.discardConversation(sourceID) == false {
                Self.disclose("the previous OpenCode conversation lease release was unconfirmed")
            }
            await local.unpin(replacementID)
            return committedSession
        } catch {
            if let request = managedSurfaceRequests[operationID], let policy {
                try await abortManagedSurfaceReplacement(request, policy: policy)
                throw error
            }
            if !committed, let provisional {
                do { try await local.retire(provisional.id) }
                catch { Self.disclose("the provisional TUI cleanup was unconfirmed") }
                await local.unpin(provisional.id)
            }
            throw error
        }
    }

    private func switchToConversation(recordID: SessionRecordID, sourceID: TerminalSessionID,
                                      replacementID: TerminalSessionID, operationID: UUID) async throws -> TerminalSession {
        guard let source = try store.record(id: recordID), source.terminal.id == sourceID,
              source.terminal.process.isLive, source.terminal.surface != .conversation else {
            throw HostFailureDiagnostics.notRunning("switchToConversation.source", request: operationID, terminal: sourceID, generation: generation)
        }
        guard let live = await local.surfaceSession(sourceID),
              let state = live.openCodeNativeTabs,
              state.snapshot.complete else {
            throw TerminalHostError.launchFailed("The OpenCode TUI tab state is not ready")
        }
        let tabs = state.snapshot.tabs.map(\.sessionID)
        let intended: HarnessSessionID?
        if case .session(let id) = state.snapshot.route { intended = id } else { intended = nil }
        // A native tab is the only selection this boundary can prove. A child route has
        // no ancestry evidence in the native-tabs snapshot, so it must fail closed
        // instead of becoming a silent Home or root substitution.
        if let intended, !tabs.contains(intended) {
            throw TerminalHostError.launchFailed(
                "The selected OpenCode child session cannot be preserved across a surface switch"
            )
        }
        guard var launch = await local.openCodeLaunchContext(sourceID)
                ?? source.terminal.openCodeResume?.launch else {
            throw TerminalHostError.launchFailed("The OpenCode TUI launch context is unavailable")
        }
        launch.bridgeID = nil
        guard let generationID = await local.serviceGeneration(sourceID) else { throw HostFailureDiagnostics.notRunning("switchToConversation.serviceGeneration", request: operationID, terminal: sourceID, generation: generation) }
        if let intended, !(await local.reserveSwitchRoot(intended, generation: generationID, operation: operationID)) {
            throw TerminalHostError.stillRunning
        }
        try await validateSwitchFence(recordID, sourceID, operationID)

        let request = OpenCodeConversationRequest(
            workingDirectory: launch.isValid ? launch.workingDirectory : source.terminal.workingDirectory,
            configuration: source.terminal.openCodeConfiguration
                ?? source.terminal.openCodeResume?.configuration,
            metadata: source.terminal.metadata
        )
        // Validate the saved configuration and capture the exact launch input before
        // the durable start intent. A missing configuration must fail while the
        // directory operation is still provably pending, never after admission.
        let isAgentChild = try store.agentChildMain(recordID) != nil
        let prepared = try await local.prepareConversation(
            request, environment: launch.environment, launchContext: launch,
            agentChild: isAgentChild
        )
        try await validateSwitchFence(recordID, sourceID, operationID)
        var committed = false
        do {
            try await beginManagedSurfaceStart(operationID)
            let created: TerminalSession
            do {
                created = try await local.createConversation(
                    request, id: replacementID, tabs: tabs, selected: intended,
                    environment: launch.environment, launchContext: launch,
                    pinned: generationID, prepared: prepared, agentChild: isAgentChild,
                    freshAgentRoot: false
                )
            } catch let error as OpenCodeServiceError {
                switch error {
                case .invalidRequest:
                    throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.unsupportedRuntime.rawValue)
                case .unavailable:
                    throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.sharedServiceUnavailable.rawValue)
                default:
                    throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.preparationFailed.rawValue)
                }
            }
            try await validateSwitchFence(recordID, sourceID, operationID)
            guard created.openCodeConversationSelected == intended else {
                throw TerminalHostError.launchFailed(
                    "The selected OpenCode session was not preserved by the conversation surface"
                )
            }
            guard await local.openCodeConversationReady(created.id, selected: intended) else {
                throw TerminalHostError.launchFailed("The OpenCode conversation did not subscribe to its selected session")
            }
            try await validateSwitchFence(recordID, sourceID, operationID)
            let adoption = await local.adoptSurfaceHistory(
                from: sourceID, into: replacementID, generation: generationID, selected: intended
            )
            guard adoption != .rejected else {
                throw TerminalHostError.launchFailed(
                    "The previous OpenCode result could not be carried across the switch"
                )
            }
            try await validateSwitchFence(recordID, sourceID, operationID)
            guard let latest = await local.surfaceSession(created.id), latest.process.isLive else {
                throw HostFailureDiagnostics.notRunning("switchToConversation.replacementNotLive", request: operationID, terminal: created.id, generation: generation)
            }
            try await validateSwitchFence(recordID, sourceID, operationID)
            guard let latestSource = try store.record(id: recordID),
                  latestSource.terminal.id == sourceID,
                   latestSource.terminal.process.isLive else { throw HostFailureDiagnostics.notRunning("switchToConversation.sourceBeforeCommit", request: operationID, terminal: sourceID, generation: generation) }
            let committedSession = try await commitSurfaceSwitch(
                created: latest, source: latestSource, target: .conversation, operationID: operationID
            )
            committed = true
            if policy != nil { return committedSession }
            do { try await local.retire(sourceID) }
            catch { Self.disclose("the retired TUI cleanup was unconfirmed") }
            await local.unpin(created.id)
            return committedSession
        } catch {
            if let request = managedSurfaceRequests[operationID], let policy {
                try await abortManagedSurfaceReplacement(request, policy: policy)
                throw error
            }
            if !committed { _ = await local.discardConversation(replacementID) }
            throw error
        }
    }

    private func prepareSurfaceTabs(_ replacementID: TerminalSessionID,
                                    desired requested: [HarnessSessionID],
                                    selected: HarnessSessionID?,
                                    recordID: SessionRecordID, sourceID: TerminalSessionID,
                                    operationID: UUID) async throws {
        var desired = requested
        if desired.isEmpty { desired = [selected].compactMap { $0 } }
        if let selected, !desired.contains(selected) { desired.append(selected) }
        try await local.waitForOpenCodeTabControl(replacementID, timeout: .seconds(10))
        try await validateSwitchFence(recordID, sourceID, operationID)
        var present = Set((try await local.openCodeTabs(replacementID))?.snapshot.tabs.map(\.sessionID) ?? [])
        for tab in desired where !present.contains(tab) {
            guard let state = try await local.openCodeTabs(replacementID),
                  state.snapshot.complete, state.snapshot.enabled, state.controlsAvailable else {
                throw TerminalHostError.launchFailed("The OpenCode TUI tab controls are unavailable")
            }
            try await local.performSystemTabOperation(
                replacementID, bridgeID: state.bridgeID,
                layoutGeneration: state.snapshot.layoutGeneration, operation: .open(tab)
            )
            present.insert(tab)
            try await validateSwitchFence(recordID, sourceID, operationID)
        }
        if let selected {
            guard let state = try await local.openCodeTabs(replacementID),
                  state.snapshot.complete, state.snapshot.enabled, state.controlsAvailable else {
                throw TerminalHostError.launchFailed("The OpenCode TUI tab controls are unavailable")
            }
            try await local.performSystemTabOperation(
                replacementID, bridgeID: state.bridgeID,
                layoutGeneration: state.snapshot.layoutGeneration, operation: .select(selected)
            )
            try await validateSwitchFence(recordID, sourceID, operationID)
        }
    }

    /// The only durable write that moves a record to its replacement lifetime.
    private func commitSurfaceSwitch(created: TerminalSession, source: RetainedSession,
                                     target: OpenCodeSurface, operationID: UUID) async throws -> TerminalSession {
        if let request = managedSurfaceRequests[operationID], let policy {
            let restoration = try await surfaceRestoration(created)
            let prepared = HostSurfaceReplacementPrepared(replacement: request.replacementRoute.current,
                context: HostRecreateContext(recordID: source.id, metadata: request.sourceContext.metadata,
                    restoration: restoration, sourceRevision: 0))
            var staged = created
            staged.openCodeResume?.launch.bridgeID = nil
            try store.prepareSurfaceReplacement(request, prepared: prepared, session: staged)
            try await policy.recordSurfaceReplacementPrepared(request, prepared: prepared)
            return try await repairManagedSurfaceReplacement(request, policy: policy)
        }
        var terminal = projected(created, previous: source.terminal)
        terminal.recordID = source.id
        terminal.title = source.terminal.title
        terminal.surface = target == .conversation ? .conversation : nil
        if target == .conversation {
            terminal.openCodeConversationTabs = created.openCodeConversationTabs
            terminal.openCodeConversationSelected = created.openCodeConversationSelected
        } else {
            terminal.openCodeConversationTabs = nil
            terminal.openCodeConversationSelected = nil
        }
        // A brief gap remains monitoring loss, never a fabricated result. The result
        // history itself was adopted by the replacement owner before this commit.
        var record = RetainedSession(
            id: source.id, generation: generation,
            terminal: terminal, revision: source.revision + 1
        )
        try persist(record)
        switchSuccessors[operationID] = terminal.id
        known[terminal.id] = record
        known.removeValue(forKey: source.terminal.id)
        await local.settleExecutionSwitch(operationID, recipient: terminal.id)
        if let result = await local.surfaceSession(terminal.id)?.activity?.status.lastTurnResult,
           result != record.terminal.activity?.status.lastTurnResult {
            record.terminal.activity?.status.lastTurnResult = result
            record.terminal.activity?.status.lastTurnDuration = result.duration
            known[terminal.id] = record
        }
        publish()
        return record.terminal
    }

    private func surfaceRestoration(_ session: TerminalSession) async throws -> HostRestoration {
        if session.surface == .conversation { return .openCodeConversation(try await liveConversationRestoration(session)) }
        guard var resume = session.openCodeResume, resume.isValid else { throw HostLifecycleIssue.recoveryUnavailable }
        resume.launch.bridgeID = nil
        return .openCode(resume)
    }

    private func managedSurfaceContext(_ request: HostSurfaceReplacementRequest) async throws -> HostRecreateContext {
        let live = try await local.surfaceSourceEndLiveState(request.source.current.terminalID)
        guard live.session.process.isLive,
              managedSurfaceStamps[request.id] == live.stamp else { throw HostLifecycleIssue.staleReview }
        _ = try commitSourceFactObservation(.init(session: live.session, stamp: live.stamp,
            processEndObserved: live.processEndObserved), terminalID: live.session.id)
        guard let record = try store.record(id: request.source.recordID),
              record.terminal.id == request.source.current.terminalID,
              record.generation == request.source.current.host.generation else { throw HostLifecycleIssue.wrongOwner }
        let restoration = try await surfaceRestoration(live.session)
        let context = HostRecreateContext(recordID: record.id, metadata: record.terminal.metadata ?? SessionMetadata(),
            restoration: restoration, sourceRevision: try store.upgradeContextRevision(recordID: record.id))
        guard context == request.sourceContext else { throw HostLifecycleIssue.staleReview }
        return context
    }

    private func reserveManagedSurfaceReplacement(recordID: SessionRecordID, sourceID: TerminalSessionID,
        target: OpenCodeSurface, operationID: UUID, draft: String?, policy: ManagedHostPolicy) async throws -> HostSurfaceReplacementRequest {
        try requireNoMaintenanceMutation(recordID: recordID)
        let live = try await local.surfaceSourceEndLiveState(sourceID)
        if target == .tui, live.session.openCodeConversationSelected == nil,
           live.session.openCodeResume?.sessionID == nil {
            throw TerminalHostError.launchFailed("Choose an OpenCode conversation before switching")
        }
        guard live.session.process.isLive, let route = try await policy.route(recordID: recordID),
              route.current == HostedTerminalReference(host: policy.reference, terminalID: sourceID) else {
            throw HostLifecycleIssue.wrongOwner
        }
        _ = try commitSourceFactObservation(.init(session: live.session, stamp: live.stamp,
            processEndObserved: live.processEndObserved), terminalID: sourceID)
        guard let record = try store.record(id: recordID) else { throw HostLifecycleIssue.unavailable }
        let restoration = try await surfaceRestoration(live.session)
        if case .openCodeConversation(let restoration) = restoration {
            try store.saveConversation(record, restoration: restoration)
        }
        guard let latest = try store.record(id: recordID) else { throw HostLifecycleIssue.unavailable }
        let request = try HostSurfaceReplacementRequest(id: operationID, build: policy.build, source: route,
            sourceContext: HostRecreateContext(recordID: recordID, metadata: latest.terminal.metadata ?? SessionMetadata(),
                restoration: restoration, sourceRevision: store.upgradeContextRevision(recordID: recordID)),
            sourceSurface: live.session.surface == .conversation ? .conversation : .tui,
            destination: target, replacementID: TerminalSessionID(),
            requestFingerprint: SessionStore.surfaceRequestFingerprint(operationID: operationID,
                destination: target, restoration: restoration, draft: draft))
        managedSurfaceStamps[operationID] = live.stamp
        _ = try store.beginSurfaceReplacement(request)
        do {
            _ = try await policy.reserveSurfaceReplacement(request)
            if let barrier = managedSurfaceReservationBarrier { try await barrier(request) }
        } catch {
            // Only exact journal/allocation absence and the unchanged route prove
            // this reservation never started. Unknown or unreadable stays charged.
            if try await policy.surfaceReplacement(operationID) == nil,
               try await policy.allocation(id: operationID) == nil,
               try await policy.attemptState(recordID: recordID, terminalID: request.replacementID) == nil,
               try await policy.route(recordID: recordID) == request.source {
                try store.abandonUnreservedSurfaceReplacement(request)
            }
            throw error
        }
        do {
            _ = try await managedSurfaceContext(request)
            try Task.checkCancellation()
        } catch {
            try await policy.abortSurfaceReplacement(request, cleanup: .notStarted)
            guard let state = try await policy.surfaceReplacement(operationID) else { throw HostLifecycleIssue.unavailable }
            try store.abortSurfaceReplacement(state, currentRoute: route)
            throw error
        }
        return request
    }

    private func beginManagedSurfaceStart(_ operationID: UUID) async throws {
        guard let request = managedSurfaceRequests[operationID], let policy else { return }
        _ = try await managedSurfaceContext(request)
        try Task.checkCancellation()
        // The caller still owns this record and source lifetime after the context
        // read. Keep that fence immediately before the durable start intent; the
        // following acquisition must never begin for a replaced or ended switch.
        guard switchOperations[request.source.recordID] == operationID else {
            throw CancellationError()
        }
        guard case .execute = try await policy.recordSurfaceReplacementStartIntent(request) else {
            throw HostLifecycleIssue.targetOutcomeUnknown
        }
    }

    private func repairManagedSurfaceReplacement(_ request: HostSurfaceReplacementRequest,
        policy: ManagedHostPolicy) async throws -> TerminalSession {
        guard var state = try await policy.surfaceReplacement(request.id), state.request == request,
              let attempt = try store.surfaceReplacementAttempt(request.id), attempt.request == request else {
            throw HostLifecycleIssue.targetOutcomeUnknown
        }
        managedSurfaceRequests[request.id] = request
        if state.phase == .aborted {
            try await finishAbortedSurfaceReplacement(request, state: state, policy: policy)
            throw HostLifecycleIssue.targetOutcomeUnknown
        }
        if state.phase == .reserved {
            // A lost prepared acknowledgement can be repaired, but a lost start
            // never authorizes another acquire or another draft delivery.
            guard let prepared = attempt.prepared else { throw HostLifecycleIssue.targetOutcomeUnknown }
            try await policy.recordSurfaceReplacementPrepared(request, prepared: prepared)
            guard let updated = try await policy.surfaceReplacement(request.id) else { throw HostLifecycleIssue.unavailable }
            state = updated
        }
        if state.phase == .prepared {
            guard request.source.current.host == policy.reference,
                  let stamp = managedSurfaceStamps[request.id] else { throw HostLifecycleIssue.targetOutcomeUnknown }
            _ = try await managedSurfaceContext(request)
            let identity = HostSourceEndAdmission.Identity(operationID: request.id, recordID: request.source.recordID,
                terminalID: request.source.current.terminalID, hostID: hostID, generation: generation,
                contextRevision: request.sourceContext.sourceRevision)
            let fence = try await local.beginSurfaceContextPublication(identity, expectedStamp: stamp)
            guard sourceEndFence == nil else {
                await local.finishSurfaceContextPublication(identity)
                throw HostLifecycleIssue.cleanupIncomplete
            }
            sourceEndFence = request.source.recordID
            let completion: Task<TerminalSession, any Error>
            do {
                let context = try await managedSurfaceContext(request)
                try Task.checkCancellation()
                try fence.assertAdmitted()
                pendingSurfacePublications.insert(request.source.recordID)
                _ = try await policy.commitSurfaceReplacement(request, sourceContext: context)
                // The exact operation/source/generation binding is irreversible now,
                // before any await or revocation can interrupt catalogue publication.
                switchSuccessors[request.id] = request.replacementID
                // This operation owns and always joins completion. End/shutdown join
                // the operation; cancelling its caller never cancels committed cleanup.
                completion = Task {
                    do {
                        try fence.assertAdmitted()
                        if let barrier = managedSurfacePublicationBarrier { try await barrier(request.replacementID) }
                        guard let committed = try await policy.surfaceReplacement(request.id),
                              let route = try await policy.route(recordID: request.source.recordID) else { throw HostLifecycleIssue.unavailable }
                        guard committed.request == request, route == request.replacementRoute else {
                            throw HostLifecycleIssue.targetOutcomeUnknown
                        }
                        let staged = try store.publishSurfaceReplacement(committed, currentRoute: route)
                        known.removeValue(forKey: request.source.current.terminalID)
                        known[request.replacementID] = staged
                    } catch {
                        sourceEndFence = nil
                        await local.finishSurfaceContextPublication(identity)
                        throw error
                    }
                    sourceEndFence = nil
                    await local.finishSurfaceContextPublication(identity)
                    return try await finishCommittedSurfaceReplacement(request, policy: policy)
                }
            } catch {
                sourceEndFence = nil
                await local.finishSurfaceContextPublication(identity)
                // Until the directory outcome is read, retain unavailable and
                // overlap capacity. Never roll back a possibly committed CAS.
                if let observed = try await policy.surfaceReplacement(request.id), observed.phase == .prepared {
                    pendingSurfacePublications.remove(request.source.recordID)
                }
                throw error
            }
            return try await completion.value
        }
        // A retained committed journal uses the same independently owned completion,
        // never a cancelled retry's task as authority to abandon its source cleanup.
        let completion = Task { try await self.finishCommittedSurfaceReplacement(request, policy: policy) }
        return try await completion.value
    }

    /// Test-only aging seam for the operation-pruning guard.
    func setSurfaceOperationDateForTesting(_ id: UUID, at date: Date) {
        operationDates[id] = date
    }



    /// A catalogue read is the production reconciliation point for an operation
    /// whose directory outcome is known but whose local acknowledgement or
    /// source release did not finish. This never launches or pastes.
    func scheduleCommittedSurfaceReconciliation() {
        guard policy != nil, !stopped, surfaceReconciliationTask == nil else { return }
        guard let counts = try? store.surfaceReplacementReconciliationCounts(),
              counts.pending > 0
                || counts.published > completedPublishedSurfaceOperations.count else { return }
        surfaceReconciliationTask = Task { [weak self] in
            await self?.reconcileCommittedSurfaceReplacements()
        }
    }

    private func reconcileCommittedSurfaceReplacements() async {
        guard !stopped, let policy else { surfaceReconciliationTask = nil; return }
        let attempts: [SessionStore.SurfaceReplacementAttempt]
        do { attempts = try store.reconcilableSurfaceReplacementAttempts() } catch {
            surfaceReconciliationTask = nil
            return
        }
        defer { surfaceReconciliationTask = nil }
        for attempt in attempts {
            let request = attempt.request
            let recordID = request.source.recordID
            let isPublished = attempt.phase == .published
            if isPublished, completedPublishedSurfaceOperations.contains(request.id) { continue }
            // A prepared row is only reconciled when no live switch owns it; its
            // owner will publish or abort it. A published row is always observed
            // so an operation another caller already completed leaves this scan.
            if !isPublished,
               stopped || recovering.contains(recordID) || endingRecords.contains(recordID)
                || switchOperations[recordID] != nil || operations[request.id] != nil { continue }
            do {
                let observed = try await policy.surfaceReplacement(request.id)
                guard let latest = try store.surfaceReplacementAttempt(request.id),
                      latest == attempt else { continue }
                // A local `.published` row proves a catalogue write, not source
                // release. Only the exact directory operation that is still
                // `.committed` on the recorded replacement route may be finished.
                guard let outcome = observed, outcome.request == request else { continue }
                let aborted = !isPublished && outcome.phase == .aborted
                if !aborted {
                    guard outcome.phase == .committed, attempt.phase != .reserved,
                          try await policy.route(recordID: recordID) == request.replacementRoute else {
                        if isPublished { completedPublishedSurfaceOperations.insert(request.id) }
                        continue
                    }
                }
                // Recheck the record exclusion after the directory/catalogue reads.
                // No suspension separates this claim from installing the joined task.
                guard !stopped, !recovering.contains(recordID), !endingRecords.contains(recordID),
                      switchOperations[recordID] == nil, operations[request.id] == nil else { continue }
                let finish = Task {
                    if aborted {
                        try await self.finishAbortedSurfaceReplacement(request, state: outcome, policy: policy)
                        throw HostLifecycleIssue.targetOutcomeUnknown
                    }
                    return try await self.finishCommittedSurfaceReplacement(request, policy: policy)
                }
                // The wrapper can be cancelled by End without cancelling the
                // committed completion it awaits.
                let completion = Task { try await finish.value }
                // Register through the same active-ownership path as a public
                // switch, so operation pruning and End resolution keep this exact
                // in-flight repair instead of aging it out as an idle cache entry.
                operations[request.id] = completion
                operationDates[request.id] = Date()
                operationRecords[request.id] = recordID
                switchOperations[recordID] = request.id
                switchContexts[request.id] = (recordID, request.source.current.terminalID)
                recovering.insert(recordID)
                defer {
                    operations.removeValue(forKey: request.id)
                    operationDates.removeValue(forKey: request.id)
                    operationRecords.removeValue(forKey: request.id)
                    switchContexts.removeValue(forKey: request.id)
                    if switchOperations[recordID] == request.id {
                        switchOperations.removeValue(forKey: recordID)
                    }
                    recovering.remove(recordID)
                }
                _ = try? await completion.value
                // Only a successful exact `.completed` observation retires this
                // published repair. `try?` flattens a transient directory read
                // failure to nil, and nil (like a thrown error) proves nothing:
                // the exact journal stays retryable for a later catalogue read.
                if isPublished,
                   let completed = try? await policy.surfaceReplacement(request.id),
                   completed.request == request, completed.phase == .completed {
                    completedPublishedSurfaceOperations.insert(request.id)
                }
            } catch {
                // Retain the exact journal and both charges. A later catalogue read
                // or the exact public operation can observe the same committed state.
                continue
            }
        }
    }

    private func finishCommittedSurfaceReplacement(_ request: HostSurfaceReplacementRequest,
        policy: ManagedHostPolicy) async throws -> TerminalSession {
        guard let committed = try await policy.surfaceReplacement(request.id),
              committed.request == request,
              committed.phase == .committed || committed.phase == .completed,
              let route = try await policy.route(recordID: request.source.recordID),
              route == request.replacementRoute else { throw HostLifecycleIssue.targetOutcomeUnknown }
        switchSuccessors[request.id] = request.replacementID
        func stage() throws -> RetainedSession {
            pendingSurfacePublications.insert(route.recordID)
            pendingInitialPublication.insert(request.replacementID)
            let record = try store.publishSurfaceReplacement(committed, currentRoute: route)
            known.removeValue(forKey: request.source.current.terminalID)
            known[request.replacementID] = record
            return record
        }
        // An already-authorized publication need not cycle through unavailable
        // while this operation revalidates the replacement and retries source cleanup.
        let alreadyLive = try !pendingSurfacePublications.contains(route.recordID)
            && !pendingInitialPublication.contains(request.replacementID)
            && known[request.replacementID]?.terminal.process.isLive == true
            && store.surfaceReplacementAttempt(request.id)?.phase == .published
            && store.recordForRoute(route).terminal.process.isLive
        var record = try alreadyLive ? store.recordForRoute(route) : stage()
        var isCurrent = false
        do {
            if let barrier = managedSurfacePublicationBarrier { try await barrier(request.replacementID) }
            if route.current.host == policy.reference,
               policy.reference == HostReference(hostID: hostID, generation: generation),
               let live = try await local.surfaceSourceEndLiveStateIfPresent(request.replacementID),
               live.session.id == request.replacementID, live.session.process.isLive,
               (live.session.surface ?? .tui) == request.destination {
                let identity = HostSourceEndAdmission.Identity(operationID: request.id, recordID: route.recordID,
                    terminalID: request.replacementID, hostID: hostID, generation: generation,
                    contextRevision: try store.upgradeContextRevision(recordID: route.recordID))
                let fence = try await local.beginSurfaceContextPublication(identity, expectedStamp: live.stamp)
                do {
                    if request.destination == .conversation {
                        let ticket = try await local.conversationServiceTicket(request.replacementID)
                        guard ticket.hostGeneration == generation else { throw HostLifecycleIssue.wrongOwner }
                    }
                    try Task.checkCancellation()
                    // End joins the committed owner. There is no suspension between
                    // its final authorization check and the catalogue transaction.
                    guard !stopped, switchOperations[route.recordID] == request.id else { throw CancellationError() }
                    guard try store.upgradeContextRevision(recordID: route.recordID) == identity.contextRevision else {
                        throw HostLifecycleIssue.staleReview
                    }
                    try fence.assertAdmitted()
                    let needsPublication = try !alreadyLive || !store.recordForRoute(route).terminal.process.isLive
                    record = try store.publishSurfaceReplacement(committed, currentRoute: route, live: true)
                    await local.settleExecutionSwitch(request.id, recipient: request.replacementID)
                    if let result = await local.surfaceSession(request.replacementID)?.activity?.status.lastTurnResult,
                       result != record.terminal.activity?.status.lastTurnResult {
                        record.terminal.activity?.status.lastTurnResult = result
                        record.terminal.activity?.status.lastTurnDuration = result.duration
                    }
                    if needsPublication { publishManagedSurfaceReplacement(record, request: request) }
                    isCurrent = true
                } catch {
                    await local.finishSurfaceContextPublication(identity)
                    throw error
                }
                await local.finishSurfaceContextPublication(identity)
            }
        } catch {
            if alreadyLive { _ = try stage() }
            throw error
        }
        if !isCurrent {
            await local.settleExecutionSwitch(request.id, recipient: nil)
            if alreadyLive { record = try stage() }
            publishManagedSurfaceReplacement(record, request: request)
        }
        if committed.phase == .committed {
            let cleanup = try await surfaceReplacementCleanup(request, source: true, policy: policy)
            try await policy.completeSurfaceReplacement(request, cleanup: cleanup)
        }
        await local.unpin(request.replacementID)
        guard isCurrent else { throw HostLifecycleIssue.targetOutcomeUnknown }
        return record.terminal
    }

    private func publishManagedSurfaceReplacement(_ record: RetainedSession, request: HostSurfaceReplacementRequest) {
        known.removeValue(forKey: request.source.current.terminalID)
        known[request.replacementID] = record
        switchSuccessors[request.id] = request.replacementID
        pendingInitialPublication.remove(request.replacementID)
        pendingSurfacePublications.remove(request.source.recordID)
        publish()
    }

    private func abortManagedSurfaceReplacement(_ request: HostSurfaceReplacementRequest,
        policy: ManagedHostPolicy) async throws {
        guard let state = try await policy.surfaceReplacement(request.id), state.request == request else { throw HostLifecycleIssue.targetOutcomeUnknown }
        if state.phase == .aborted {
            try await finishAbortedSurfaceReplacement(request, state: state, policy: policy)
            return
        }
        guard state.phase == .reserved || state.phase == .prepared else { return }
        let cleanup: HostSurfaceReplacementCleanup
        if state.phase == .reserved,
           let attempt = try await policy.attemptState(recordID: request.source.recordID,
                terminalID: request.replacementRoute.current.terminalID),
           attempt.state == .pending, attempt.outcome == nil {
            // Positive pending/no-start fence, not inference from a missing
            // allocation receipt. After the durable start intent the operation
            // is unknown even if acquisition failed before creating a lease;
            // that uncertainty must stay charged rather than become `notStarted`.
            cleanup = .notStarted
        } else {
            // End cancels the switch caller, not its owned rollback. Join the
            // positive reap/cleanup before permitting End to resolve the source.
            let rollback = Task { try await self.surfaceReplacementCleanup(request, source: false, policy: policy) }
            cleanup = try await rollback.value
        }
        try await policy.abortSurfaceReplacement(request, cleanup: cleanup)
        guard let aborted = try await policy.surfaceReplacement(request.id) else { throw HostLifecycleIssue.unavailable }
        try await finishAbortedSurfaceReplacement(request, state: aborted, policy: policy)
    }

    private func finishAbortedSurfaceReplacement(_ request: HostSurfaceReplacementRequest,
        state: HostSurfaceReplacementState, policy: ManagedHostPolicy) async throws {
        let recordID = request.source.recordID
        guard state.request == request, state.phase == .aborted,
              let route = try await policy.route(recordID: recordID),
              switchOperations[recordID] == request.id,
              let attempt = try store.surfaceReplacementAttempt(request.id), attempt.request == request,
              attempt.phase != .published else { throw HostLifecycleIssue.targetOutcomeUnknown }
        if route == request.source {
            _ = try store.recordForRoute(route)
            if attempt.phase != .aborted { try store.abortSurfaceReplacement(state, currentRoute: route) }
        }
        pendingInitialPublication.remove(request.replacementID)
        pendingSurfacePublications.remove(recordID)
        await local.settleExecutionSwitch(request.id, recipient: route == request.source ? route.current.terminalID : nil)
        publish()
    }

    private func surfaceReplacementCleanup(_ request: HostSurfaceReplacementRequest, source: Bool,
        policy: ManagedHostPolicy) async throws -> HostSurfaceReplacementCleanup {
        let terminal = source ? request.source.current : request.replacementRoute.current
        let surface = source ? request.sourceSurface : request.destination
        guard let allocation = try await policy.attemptState(recordID: request.source.recordID,
            terminalID: terminal.terminalID) else { throw HostLifecycleIssue.targetOutcomeUnknown }
        if surface == .conversation {
            let purpose: HostConversationStopPurpose = source ? .replacementRelease : .provisionalDiscard
            let receipt = try await stopManagedConversation(recordID: request.source.recordID,
                allocationID: allocation.operationID, operationID: request.id, terminal: terminal,
                purpose: purpose, policy: policy)
            return .conversation(receipt, cleanup: .confirmed)
        }
        if try store.hasObservedProcessEnd(recordID: request.source.recordID, terminalID: terminal.terminalID,
            host: terminal.host), try store.attemptCleanup(recordID: request.source.recordID,
                terminalID: terminal.terminalID, host: terminal.host) == .confirmed {
            return .pty(HostOrdinaryEndFact(recordID: request.source.recordID,
                operationID: allocation.operationID, terminal: terminal))
        }
        guard try store.attemptCleanup(recordID: request.source.recordID, terminalID: terminal.terminalID,
            host: terminal.host) != .unconfirmed else { throw HostLifecycleIssue.sourceEndUnconfirmed }
        guard terminal.host == policy.reference else { throw HostLifecycleIssue.sourceEndUnconfirmed }
        try store.recordAttemptCleanup(recordID: request.source.recordID, terminalID: terminal.terminalID,
            host: terminal.host, state: .unconfirmed)
        try await local.retire(terminal.terminalID)
        let observed = try await local.waitForRetiredPTY(terminal.terminalID)
        try store.recordSurfaceReplacementPTYEnd(request, source: source, observed: observed)
        try store.recordAttemptCleanup(recordID: request.source.recordID, terminalID: terminal.terminalID,
            host: terminal.host, state: .confirmed)
        return .pty(HostOrdinaryEndFact(recordID: request.source.recordID,
            operationID: allocation.operationID, terminal: terminal))
    }

    func stopManagedConversation(recordID: SessionRecordID, allocationID: UUID, operationID: UUID,
        terminal: HostedTerminalReference, purpose: HostConversationStopPurpose,
        policy: ManagedHostPolicy, commitment: HostSourceEndCommitment? = nil) async throws -> HostConversationStopReceipt {
        let identity: HostConversationStopIdentity
        if let retained = try store.conversationStopIntent(allocationID: allocationID, operationID: operationID, purpose: purpose) {
            identity = retained
        } else {
            guard terminal.host == policy.reference,
                  try store.attemptCleanup(recordID: recordID, terminalID: terminal.terminalID,
                    host: terminal.host) != .unconfirmed,
                  try !store.unresolvedConversationStops().contains(where: { $0.terminal == terminal }) else {
                throw HostLifecycleIssue.sourceEndUnconfirmed
            }
            let ticket = try await local.conversationServiceTicket(terminal.terminalID)
            identity = HostConversationStopIdentity(recordID: recordID, allocationID: allocationID,
                operationID: operationID, terminal: terminal, ticket: ticket, purpose: purpose)
        }
        guard identity.recordID == recordID, identity.terminal == terminal,
              identity.allocationID == allocationID, identity.operationID == operationID,
              identity.purpose == purpose else { throw HostLifecycleIssue.wrongOwner }
        if let saved = try store.conversationStop(identity), saved.cleanupConfirmed { return saved.receipt }
        try store.recordConversationStopIntent(identity)
        let receipt = try await local.stopConversation(identity, commitment: commitment)
        try receipt.validate(expected: identity)
        try store.recordAttemptCleanup(recordID: recordID, terminalID: terminal.terminalID,
            host: terminal.host, state: .confirmed)
        try store.recordConversationStop(receipt, cleanupConfirmed: true)
        return receipt
    }

    func endManagedConversation(_ record: RetainedSession, reason: SessionRetentionReason,
        policy: ManagedHostPolicy) async throws {
        let terminal = HostedTerminalReference(host: HostReference(hostID: hostID, generation: record.generation),
            terminalID: record.terminal.id)
        guard let allocation = try await policy.attemptState(recordID: record.id, terminalID: record.terminal.id) else {
            throw HostLifecycleIssue.wrongOwner
        }
        try requireNoMaintenanceMutation(recordID: record.id)
        try await policy.recordAttemptEndIntent(recordID: record.id, terminalID: record.terminal.id, host: terminal.host)
        try requireNoMaintenanceMutation(recordID: record.id)
        try markEnding(record.terminal.id, reason: reason)
        let receipt = try await stopManagedConversation(recordID: record.id, allocationID: allocation.operationID,
            operationID: allocation.operationID, terminal: terminal, purpose: .userEnd, policy: policy)
        try await policy.recordConversationStop(receipt, cleanupConfirmed: true)
        if try store.operation(id: allocation.operationID) != nil {
            try store.recordOperationOutcome(id: allocation.operationID, state: .ended, session: nil)
        }
        guard var ended = try store.record(id: record.id), ended.terminal.id == record.terminal.id else {
            throw HostLifecycleIssue.wrongOwner
        }
        ended.terminal.process = .exited(code: nil)
        ended.terminal.retentionReason = reason
        ended.revision += 1
        try persist(ended)
        known[ended.terminal.id] = ended
        publish()
    }

    private static func disclose(_ message: String) {
        FileHandle.standardError.write(Data("muxhaven: \(message)\n".utf8))
    }
    func recoverConversation(
        _ target: OpenCodeResumeContext,
        configuration: OpenCodeConfigurationReference?,
        replacement: RetainedSession
    ) async throws -> TerminalSession {
        let previous = replacement.terminal
        let targetID = target.sessionID
        // A user-confirmed target always wins: it must be present and selected even when
        // the record's last selection was another tab. Old tabs are restored only when
        // they were captured against the same compatible storage/context; changed or
        // unknown storage fails closed to the target alone.
        let tabs: [HarnessSessionID]
        if let previousLaunch = previous.openCodeResume?.launch,
           Self.compatibleStorage(previousLaunch, target.launch) {
            var restored = previous.openCodeConversationTabs ?? []
            if !restored.contains(targetID) { restored.append(targetID) }
            tabs = restored
        } else {
            tabs = [targetID]
        }
        let request = OpenCodeConversationRequest(
            workingDirectory: target.launch.workingDirectory,
            configuration: configuration,
            metadata: previous.metadata
        )
        let id = TerminalSessionID()
        let isAgentChild = try store.agentChildMain(replacement.id) != nil
        let created = try await local.createConversation(
            request, id: id, tabs: tabs, selected: targetID,
            environment: target.launch.environment, launchContext: target.launch,
            agentChild: isAgentChild, freshAgentRoot: false
        )
        guard !stopped, !Task.isCancelled else {
            await local.discardConversation(created.id)
            if Task.isCancelled { throw CancellationError() }
            throw HostFailureDiagnostics.notRunning("recoverConversation.stoppedAfterCreate", terminal: created.id, generation: generation, stopped: stopped)
        }
        var resume = target
        resume.configuration = configuration
        resume.evidence = .managedResume
        resume.observedAt = Date()
        resume.launch.bridgeID = nil
        do {
            return try retainConversation(
                created, recordID: replacement.id, previous: previous,
                revision: replacement.revision + 1, resume: resume
            )
        } catch {
            await discardConversation(created.id)
            throw error
        }
    }

    /// Storage and project context that a saved session ID belongs to. Old tabs may be
    /// retargeted only when both launch contexts agree on every selector.
    static func compatibleStorage(_ lhs: OpenCodeLaunchContext,
                                          _ rhs: OpenCodeLaunchContext) -> Bool {
        lhs.workingDirectory == rhs.workingDirectory && lhs.home == rhs.home
            && lhs.dataHome == rhs.dataHome && lhs.configHome == rhs.configHome
            && lhs.stateHome == rhs.stateHome && lhs.databaseOverride == rhs.databaseOverride
    }

    static func conversationRestoration(for target: OpenCodeResumeContext,
        saved: HostConversationRestoration?) throws -> HostConversationRestoration {
        var launch = target.launch
        launch.bridgeID = nil
        var tabs = saved.flatMap { compatibleStorage($0.launch, launch) ? $0.tabs : nil } ?? []
        if !tabs.contains(target.sessionID) { tabs.append(target.sessionID) }
        return try HostConversationRestoration(launch: launch, configuration: target.configuration,
            tabs: tabs, selected: target.sessionID)
    }

    private func retainConversation(
        _ created: TerminalSession,
        recordID: SessionRecordID,
        previous: TerminalSession,
        revision: UInt64,
        resume: OpenCodeResumeContext?
    ) throws -> TerminalSession {
        var terminal = projected(created, previous: previous)
        terminal.surface = .conversation
        terminal.recordID = recordID
        if let resume { terminal.openCodeResume = resume }
        let record = RetainedSession(id: recordID, generation: generation, terminal: terminal, revision: revision)
        do { try persist(record) } catch { throw error }
        known[record.terminal.id] = record
        if previous.id != record.terminal.id { known.removeValue(forKey: previous.id) }
        publish()
        return record.terminal
    }

    /// Persistence failed after the Host had already started a surface. Release its
    /// provisional lease without End; the original error is preserved and cleanup
    /// failure is disclosed.
    private func discardConversation(_ id: TerminalSessionID) async {
        if !(await local.discardConversation(id)) {
            FileHandle.standardError.write(
                Data("MuxHaven: conversation cleanup after record failure was unconfirmed\n".utf8)
            )
        }
    }
}
