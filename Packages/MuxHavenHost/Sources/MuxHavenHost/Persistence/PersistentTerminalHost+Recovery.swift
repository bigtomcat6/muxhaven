import Foundation
import MuxHavenCore
import MuxHavenIngress

extension PersistentTerminalHost {
    /// Shared bounded idempotence cache for recovery and surface switches.
    func pruneOperations() {
        let cutoff = Date().addingTimeInterval(-120)
        for (key, date) in operationDates where date < cutoff {
            guard switchContexts[key] == nil else { continue }
            operationDates.removeValue(forKey: key)
            operations.removeValue(forKey: key)
            operationRequests.removeValue(forKey: key)
            switchSuccessors.removeValue(forKey: key)
            if let recordID = operationRecords.removeValue(forKey: key),
               switchOperations[recordID] == key {
                switchOperations.removeValue(forKey: recordID)
            }
            switchContexts.removeValue(forKey: key)
            managedSurfaceRequests.removeValue(forKey: key)
            managedSurfaceStamps.removeValue(forKey: key)
        }
    }

    public func recover(_ id: TerminalSessionID, configuration: OpenCodeConfigurationReference?, operationID: UUID,
                        target explicitTarget: OpenCodeResumeContext?, newConversation: Bool = false) async throws -> TerminalSession {
        if let policy {
            guard let record = try store.record(terminalID: id) else {
                throw TerminalHostError.unknownTerminal
            }
            guard sourceEndFence != record.id else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
            }
            try requireNoMaintenanceMutation(recordID: record.id)
            try await policy.validateOwner(recordID: record.id, terminalID: id)
            try requireNoMaintenanceMutation(recordID: record.id)
            if try store.isAttemptTransferred(terminalID: id) {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
            }
            try await policy.requireAllocation()
            try requireNoMaintenanceMutation(recordID: record.id)
            // Managed recovery must use the acknowledged transfer path, not spawn directly.
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
        }
        pruneOperations()
        let request = HostOperationRequest.recovery(
            terminalID: id, configuration: configuration, target: explicitTarget,
            newConversation: newConversation
        )
        if let operation = operations[operationID] {
            guard operationRequests[operationID] == request else {
                throw TerminalHostError.launchFailed("This operation ID is already in use for another request")
            }
            return try await operation.value
        }
        guard let record = try store.record(terminalID: id), !record.terminal.process.isLive,
              !recovering.contains(record.id), !endingRecords.contains(record.id) else {
            throw TerminalHostError.stillRunning
        }
        guard sourceEndFence != record.id else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        try requireNoMaintenanceMutation(recordID: record.id)
        guard operations.count < 2048 else { throw TerminalHostError.tooManyTerminals }
        recovering.insert(record.id)
        operationRequests[operationID] = request
        let task = Task { try await self.performRecovery(record, configuration: configuration, target: explicitTarget, newConversation: newConversation) }
        operations[operationID] = task; operationDates[operationID] = Date()
        defer { recovering.remove(record.id) }
        return try await task.value
    }

    private func performRecovery(_ record: RetainedSession, configuration: OpenCodeConfigurationReference?,
                                 target explicitTarget: OpenCodeResumeContext?, newConversation: Bool) async throws -> TerminalSession {
        let previous = record.terminal
        var spec = TerminalLaunchSpec.loginShell(workingDirectory: previous.workingDirectory)
        spec.openCodeConfiguration = configuration
        let originalHarness = previous.recoveryHarness ?? previous.harness
        let kind: HarnessKind
        if newConversation {
            kind = explicitTarget == nil ? originalHarness : .opencode
        } else if explicitTarget != nil {
            kind = .opencode
        } else {
            kind = originalHarness
        }
        if !newConversation, explicitTarget == nil, originalHarness == .codexCLI {
            throw TerminalHostError.launchFailed("Conversation recovery is currently supported for OpenCode and Claude Code; open a new terminal for this harness")
        }
        var descriptor = explicitTarget ?? previous.openCodeResume
        switch kind {
        case .opencode:
            if newConversation, descriptor == nil {
                descriptor = OpenCodeResumeContext(sessionID: HarnessSessionID(""), launch: .capture(directory: previous.workingDirectory, environment: ProcessInfo.processInfo.environment))
            }
            guard var target = descriptor, newConversation ? target.launch.isValid : target.isValid else {
                throw TerminalHostError.launchFailed("Choose the OpenCode conversation and project to restore")
            }
            target.configuration = configuration
            spec.directHarnessStartup = true
            spec.workingDirectory = target.launch.workingDirectory
            spec.environment = target.launch.environment
            for key in ["XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME"] { spec.environment[key] = target.launch.environment[key] ?? "" }
            if !newConversation {
                try await recoveryValidator(target, configuration)
                spec.environment["MUXHAVEN_OPENCODE_RECOVERY_PROFILE"] = (target.launch.profile ?? .v1).rawValue
                if target.launch.profile?.isV2 == true {
                    spec.environment["MUXHAVEN_OPENCODE_RECOVERY_VERSION"] = target.launch.reportedVersion
                }
            }
            spec.startup = HarnessStartup(harness: .opencode, resumeSessionID: newConversation ? nil : target.sessionID)
            spec.openCodeConfiguration = configuration
            descriptor = newConversation ? nil : target
        case .shell:
            break
        case .claudeCode:
            spec.harness = .claudeCode
            if newConversation {
                // Start Fresh keeps a separate new PTY with no inherited conversation.
                spec.startup = HarnessStartup(harness: .claudeCode)
            } else {
                guard let session = previous.claudeCodeSession,
                      UUID(uuidString: session.sessionID.rawValue) != nil else {
                    throw TerminalHostError.launchFailed("The last confirmed Claude Code session is unavailable")
                }
                spec.directHarnessStartup = true
                spec.startup = HarnessStartup(harness: .claudeCode, resumeSessionID: session.sessionID)
                spec.claudeCodeSession = session.resuming
                if !session.title.isEmpty { spec.title = session.title }
            }
        case .codexCLI:
            spec.harness = .codexCLI
            spec.startup = HarnessStartup(harness: .codexCLI)
        }
        observeRecoveryLaunch()
        guard var replacement = try store.record(id: record.id), replacement.terminal.id == previous.id,
              !replacement.terminal.process.isLive else { throw TerminalHostError.unknownTerminal }
        if newConversation { replacement.terminal.openCodeResume = nil }
        if !newConversation, kind == .opencode, previous.surface == .conversation,
           let target = descriptor, OpenCodeConversationCompatibility.supports(target.launch.reportedVersion) {
            return try await recoverConversation(target, configuration: configuration, replacement: replacement)
        }
        if var descriptor, kind == .opencode {
            descriptor.evidence = explicitTarget == nil ? .managedResume : .explicitSelection
            descriptor.observedAt = Date()
            replacement.terminal.openCodeResume = descriptor
        }
        if let expected = spec.claudeCodeSession?.sessionID {
            if let launchPreferences { spec.shellIntegrationEnabled = launchPreferences.load().shellIntegration }
            let id = TerminalSessionID()
            let proof = try await verifyClaudeRestore(spec, terminalID: id, expected: expected,
                                                      replacing: replacement)
            do {
                // Metadata may have changed while the provisional launch was waiting.
                guard let latest = try store.record(id: record.id), latest.terminal.id == previous.id,
                      !latest.terminal.process.isLive,
                      latest.terminal.claudeCodeSession?.sessionID == expected else {
                    throw TerminalHostError.unknownTerminal
                }
                replacement = RetainedSession(id: latest.id, generation: generation,
                    terminal: projected(proof.session, previous: latest.terminal), revision: latest.revision + 1)
                replacement.terminal.retentionReason = nil
                try persistVerifiedClaudeRestore(replacement, credentialHash: proof.credentialHash)
            } catch {
                try? await local.terminate(id)
                throw error
            }
            known.removeValue(forKey: previous.id)
            known[id] = replacement
            publish()
            return replacement.terminal
        }
        var created = try await spawn(spec, replacing: replacement)
        if let descriptor, kind == .opencode, var saved = try store.record(terminalID: created.id) {
            var verified = descriptor
            if let launch = created.openCodeResume?.launch { verified.launch = launch }
            verified.launch.bridgeID = nil
            verified.evidence = explicitTarget == nil ? .managedResume : .explicitSelection
            verified.observedAt = Date()
            saved.terminal.openCodeResume = verified; saved.terminal.harness = .opencode
            try persist(saved); known[created.id] = saved
            created = saved.terminal
        }
        return created
    }

    /// The caller may commit a replacement only after its own PTY reports the
    /// reviewed conversation. Leave the original catalogue row untouched on failure.
    func createVerifiedClaudeResume(_ spec: TerminalLaunchSpec, terminalID: TerminalSessionID,
                                    expected: HarnessSessionID,
                                    orchestration: ClaudeAgentOrchestrationLaunch? = nil) async throws -> TerminalSession {
        if let orchestration {
            guard let agentLaunchAdapter else { throw AgentOrchestrationError.unsupported }
            _ = try await agentLaunchAdapter(spec, terminalID, orchestration)
        } else {
            _ = try await local.create(spec, id: terminalID)
        }
        guard await local.awaitManagedClaudeResume(terminalID, expected: expected,
                                                   until: .now + .seconds(10)),
              let live = await local.liveSession(terminalID), live.process == .running,
              live.claudeCodeSession?.sessionID == expected, !stopped, !Task.isCancelled else {
            try? await local.terminate(terminalID)
            throw TerminalHostError.launchFailed(HostLifecycleIssue.recoveryUnavailable.rawValue)
        }
        return live
    }

    /// The authorized import calls this only after pinning the target. A foreign
    /// source must remain an ordinary Claude restore even if it has the same record ID.
    func verifyClaudeRestore(_ spec: TerminalLaunchSpec, terminalID: TerminalSessionID,
                             expected: HarnessSessionID, source: HostRecordRoute) async throws
        -> (session: TerminalSession, credentialHash: String?) {
        let prior = if source.current.host.hostID == hostID {
            try store.record(terminalID: source.current.terminalID)
        } else { nil as RetainedSession? }
        guard let prior, prior.id == source.recordID else {
            return (try await createVerifiedClaudeResume(spec, terminalID: terminalID, expected: expected), nil)
        }
        return try await verifyClaudeRestore(spec, terminalID: terminalID, expected: expected, replacing: prior)
    }

    private func verifyClaudeRestore(_ spec: TerminalLaunchSpec, terminalID: TerminalSessionID,
                                     expected: HarnessSessionID, replacing source: RetainedSession) async throws
        -> (session: TerminalSession, credentialHash: String?) {
        guard let member = try store.agentMember(recordID: source.id),
              member.role == .main else {
            return (try await createVerifiedClaudeResume(spec, terminalID: terminalID, expected: expected), nil)
        }
        guard !source.terminal.process.isLive, member.mainID == source.id,
              agentOrchestrationRevision != nil, let socket = agentSocketURL else {
            throw AgentOrchestrationError.unavailable
        }
        let credential = agentCredentialGenerator()
        let hash = try AgentOrchestrationRuntime.credentialHash(credential)
        let launch = ClaudeAgentOrchestrationLaunch(credential: credential, socket: socket,
                                                   helperExecutable: agentHelperExecutable)
        let live = try await createVerifiedClaudeResume(spec, terminalID: terminalID, expected: expected,
                                                        orchestration: launch)
        return (live, hash)
    }

    /// Publish the new digest and exact catalogue attempt together, never the bearer.
    /// For a managed import, command admission also waits for route publication.
    func persistVerifiedClaudeRestore(_ record: RetainedSession, credentialHash: String?) throws {
        guard let credentialHash else { return try persist(record) }
        try store.agentTransaction {
            try persist(record)
            try store.rotateAgentCredential(mainID: record.id, hash: credentialHash,
                                            generation: generation, at: agentNow())
        }
    }

    public nonisolated static func validateNativeRecovery(_ target: OpenCodeResumeContext, _ configuration: OpenCodeConfigurationReference?) async throws {
        try await validateNativeRecovery(
            target, configuration, shell: accountRecoveryShell(target),
            baseEnvironment: ProcessInfo.processInfo.environment)
    }

    /// The same lookup and validation with an explicit shell and ambient
    /// environment. Fixtures use this so their provider discovery does not
    /// depend on the test account's login shell or startup files.
    nonisolated static func validateNativeRecovery(
        _ target: OpenCodeResumeContext, _ configuration: OpenCodeConfigurationReference?,
        shell: String, baseEnvironment: [String: String]
    ) async throws {
        let executable = try await recoveryExecutable(
            target, shell: shell, baseEnvironment: baseEnvironment)
        try await OpenCodeRecovery.validate(target, executable: executable, configuration: configuration)
    }

    public nonisolated static func resolveNativeRecovery(_ target: OpenCodeResumeContext, _ configuration: OpenCodeConfigurationReference?) async throws -> OpenCodeResumeContext {
        try await proposeNativeRecovery(target, configuration).resolved
    }

    public nonisolated static func proposeNativeRecovery(_ target: OpenCodeResumeContext, _ configuration: OpenCodeConfigurationReference?) async throws -> OpenCodeRecoveryProposal {
        let executable = try await recoveryExecutable(
            target, shell: accountRecoveryShell(target),
            baseEnvironment: ProcessInfo.processInfo.environment)
        return try await OpenCodeRecovery.proposal(target, executable: executable, configuration: configuration)
    }

    private nonisolated static func accountRecoveryShell(_ target: OpenCodeResumeContext) -> String {
        TerminalLaunchSpec.loginShell(workingDirectory: target.launch.workingDirectory).executable
    }

    private nonisolated static func recoveryExecutable(
        _ target: OpenCodeResumeContext, shell: String, baseEnvironment: [String: String]
    ) async throws -> URL {
        var environment = AgentMessagingOperatorPolicy.removingPeerAnswers(from: baseEnvironment)
        environment.merge(target.launch.environment) { _, new in new }
        for key in ["XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME"] { environment[key] = target.launch.environment[key] ?? "" }
        let locator = HarnessLocator(shell: shell, environment: environment)
        let resolution = await locator.resolution(for: .opencode)
        try Task.checkCancellation()
        switch resolution {
        case .found(let executable): return executable
        case .missing: throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.openCodeUnavailable.rawValue)
        case .failed: throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.discoveryUnavailable.rawValue)
        }
    }

    private func observeRecoveryLaunch() {
        // create() starts the observation lazily; recovery can be the first operation after reboot.
        _ = sessions()
    }
}
