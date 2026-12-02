#if canImport(Darwin)
import CSQLite
import Darwin
import Foundation
import MuxHavenCore
import MuxHavenIngress
import Testing
@testable import MuxHavenHost

/// A real Host and PTY fixture around the controlled OpenCode executable. The GUI and
/// TUI share one fake core; tests observe only Host state and the fixture process log.
@Suite(.serialized, .timeLimit(.minutes(3)))
struct OpenCodeSurfaceSwitchTests {
    @Test func localConversationStopIsPurposeBoundAndNeverPTYObservation() async throws {
        let fixture = try await Self.make()
        try await withFixture(fixture) { f in
            var stage = "createConversation"
            do {
                let session = try await f.local.createConversation(.init(workingDirectory: f.service.root.path))
                stage = "conversationServiceTicket"
                let ticket = try await f.local.conversationServiceTicket(session.id)
                stage = "conversationSourceEndLiveState"
                let state = try await f.local.conversationSourceEndLiveState(session.id)
                #expect(state.session.surface == .conversation)
                #expect(!state.processEndObserved)
                let identity = HostConversationStopIdentity(recordID: SessionRecordID(), allocationID: UUID(),
                    operationID: UUID(), terminal: .init(host: .init(hostID: UUID(), generation: ticket.hostGeneration),
                                                       terminalID: session.id), ticket: ticket, purpose: .provisionalDiscard)
                stage = "stopConversation"
                let receipt = try await f.local.stopConversation(identity)
                stage = "validateExactReceipt"
                try receipt.validate(expected: identity)
                stage = "stopReplay"
                #expect(try await f.local.stopConversation(identity) == receipt)
                stage = "sourceEndAbsent"
                #expect(await f.local.sourceEndLiveStateIfPresent(session.id) == nil)
                let foreign = HostConversationStopIdentity(recordID: identity.recordID, allocationID: identity.allocationID,
                    operationID: UUID(), terminal: identity.terminal, ticket: ticket, purpose: .userEnd)
                stage = "foreignPurposeRejected"
                await #expect(throws: HostLifecycleIssue.wrongOwner) {
                    _ = try await f.local.stopConversation(foreign)
                }
                stage = "noInterrupt"
                #expect(try f.service.events().filter { $0.hasPrefix("interrupt:") }.isEmpty)
            } catch {
                Issue.record("localConversationStopIsPurposeBoundAndNeverPTYObservation \(f.service.failureContext(stage: stage, error: error))")
                throw error
            }
        }
    }

    @Test func peerDeliveryThroughTheHostSeamPostsOnceAndASwitchIsRefusedUntilItEnds() async throws {
        let root = HarnessSessionID("ses_root")
        let otherRoot = HarnessSessionID("ses_unrelated")
        let fixture = try await Self.make(mode: "wire", history: [root.rawValue, otherRoot.rawValue],
            tuiTabs: [root.rawValue], tuiSelected: root.rawValue,
            activeSession: root.rawValue, sseHold: true, messaging: true)
        try await withFixture(fixture) { f in
            var stage = "createTUI"
            do {
                let source = try await createTUI(f, resume: root)
                let registry = try #require(await f.local.openCodeServicesForTesting())
                let ticket = try #require(await registry.boundTicket(for: source.id))
                let reader = try #require(await registry.generationEvents(ticket))
                try await eventually(timeout: .seconds(15)) {
                    await reader.boundRoot(ticket) == .init(
                        session: root, directory: f.service.root.resolvingSymlinksInPath().standardizedFileURL.path)
                }

                stage = "createSender"
                let sender = try await f.host.create(TerminalLaunchSpec(
                    executable: "/bin/sh", arguments: ["-c", "exec /bin/sleep 30"],
                    environment: ["ENV": "", "BASH_ENV": ""],
                    workingDirectory: f.service.root.path, title: "Sender", harness: .shell))
                let token = try #require(await f.local.agentMessagingToken(for: sender.id))
                let identity = AgentMessagingIdentity.terminal(
                    id: sender.id.rawValue.uuidString, credential: token)
                let target = AgentMessagingCatalogue.shortID(source.id)

                stage = "waitForReadyCatalogue"
                try await eventually(timeout: .seconds(10)) {
                    let response = await f.local.agentMessagingRespond(
                        to: .init(identity: identity, operation: .list))
                    return response.sessions?.first {
                        $0.terminalID == source.id.rawValue.uuidString
                    }?.availability == .receivesNow
                }

                stage = "send"
                // The delivery path holds its own gate reservation through the
                // POST. It must not read that reservation back as a native view.
                let sent = await f.local.agentMessagingRespond(to: .init(
                    identity: identity, operation: .send(target: target, message: "peer hello")))
                #expect(sent.receipt?.outcome == .submitted)
                let peerPath = "/api/session/\(root.rawValue)/" + OpenCodeAgentMessageRoute.peer
                #expect(try f.service.events().filter { $0 == "interrupt:\(peerPath)" }.count == 1)

                stage = "otherTerminalsOnSameCore"
                let native = try await f.local.createConversation(.init(workingDirectory: f.service.root.path),
                    id: .init(), tabs: [root], selected: root, pinned: ticket.serviceGeneration)
                let unrelated = try await f.local.createConversation(.init(workingDirectory: f.service.root.path),
                    id: .init(), tabs: [otherRoot], selected: otherRoot, pinned: ticket.serviceGeneration)
                let nativeTicket = try #require(await registry.boundTicket(for: native.id))
                #expect(nativeTicket.serviceGeneration == ticket.serviceGeneration)
                #expect(await reader.boundRoot(nativeTicket)?.session == root)
                let view = try await f.local.attachConversation(native.id)
                let blocked = await f.local.agentMessagingRespond(to: .init(
                    identity: identity, operation: .send(target: target, message: "must not post")))
                #expect(blocked.receipt?.outcome == .refused)
                #expect(try f.service.events().filter { $0 == "interrupt:\(peerPath)" }.count == 1)
                await f.local.detach(view.id)

                stage = "unknownAcquisitionThenUnrelatedView"
                let local = f.local
                await local.setConversationAcquisitionBarrierForTesting {
                    let unknown = await local.agentMessagingRespond(to: .init(
                        identity: identity, operation: .send(target: target, message: "unknown acquisition")))
                    #expect(unknown.receipt?.outcome == .refused)
                    #expect(unknown.receipt?.explanation == AgentMessagingReceiptText.refusal(.nativeViewActive))
                }
                let otherView = try await local.attachConversation(unrelated.id)
                await local.setConversationAcquisitionBarrierForTesting(nil)

                stage = "competingSwitchAndAcquisitionDuringRealDelivery"
                let host = f.host
                await registry.setAgentMessageRootLookupBarrierForTesting {
                    await #expect(throws: TerminalHostError.stillRunning) {
                        _ = try await host.switchSurface(source.id, to: .conversation,
                                                         operationID: UUID(), draft: nil)
                    }
                    await #expect(throws: TerminalHostError.stillRunning) {
                        _ = try await local.attachConversation(native.id)
                    }
                }
                let other = await local.agentMessagingRespond(to: .init(
                    identity: identity, operation: .send(target: target, message: "unrelated view must not block")))
                #expect(other.receipt?.outcome == .submitted)
                #expect(try f.service.events().filter { $0 == "interrupt:\(peerPath)" }.count == 2)
                await local.detach(otherView.id)

                stage = "releaseDuringFinalRootLookup"
                await registry.setAgentMessageRootLookupBarrierForTesting {
                    // Keep the same process alive through the other leases. A
                    // captured root is still valid data but no longer owned.
                    do { try await registry.release(ticket) }
                    catch { Issue.record("fixture release failed: \(error)") }
                }
                let prior = try f.service.events().filter { $0 == "interrupt:\(peerPath)" }.count
                let released = await f.local.agentMessagingRespond(to: .init(
                    identity: identity, operation: .send(target: target, message: "released lease")))
                #expect(await registry.boundTicket(for: source.id) == nil)
                #expect(released.receipt?.outcome == .refused)
                #expect(try f.service.events().filter { $0 == "interrupt:\(peerPath)" }.count == prior)
                await registry.setAgentMessageRootLookupBarrierForTesting(nil)
                let after = try await local.attachConversation(native.id)
                await local.detach(after.id)
            } catch {
                Issue.record("peerDeliveryThroughTheHostSeam \(f.service.failureContext(stage: stage, error: error))")
                throw error
            }
        }
    }

    @Test func openCodePermissionRevokedDuringPreflightDoesNotPost() async throws {
        let root = HarnessSessionID("ses_root")
        let preferences = try MessagingPreferencesFixture(true)
        let fixture = try await Self.make(mode: "wire", history: [root.rawValue],
            tuiTabs: [root.rawValue], tuiSelected: root.rawValue,
            activeSession: root.rawValue, sseHold: true, messaging: true,
            preferences: preferences.store,
            pendingPermission: #"{"id":"per_secret","sessionID":"ses_root","action":"read","resources":["/etc/passwd"],"save":[],"source":{"type":"tool","id":"tool_1","messageID":"msg_1"}}"#)
        do {
            try await withFixture(fixture) { f in
                let target = try await createTUI(f, resume: root)
                let registry = try #require(await f.local.openCodeServicesForTesting())
                let sender = try await f.host.create(.init(
                    executable: "/bin/sh", arguments: ["-c", "exec /bin/sleep 30"],
                    environment: ["ENV": "", "BASH_ENV": ""],
                    workingDirectory: f.service.root.path, title: "Sender", harness: .shell))
                let token = try #require(await f.local.agentMessagingToken(for: sender.id))
                let identity = AgentMessagingIdentity.terminal(
                    id: sender.id.rawValue.uuidString, credential: token)

                let gate = AsyncTestGate()
                let entered = AsyncStream<Void>.makeStream()
                await registry.setAgentMessageAnswerPreflightBarrierForTesting {
                    entered.continuation.yield()
                    await gate.wait()
                }
                let local = f.local
                let answer = Task {
                    defer { entered.continuation.finish() }
                    return await local.agentMessagingRespond(to: .init(
                        identity: identity,
                        operation: .answer(
                            target: AgentMessagingCatalogue.shortID(target.id),
                            requestID: "per_secret", answer: .allowOnce)))
                }
                var signal = entered.stream.makeAsyncIterator()
                try #require(await signal.next() != nil)
                // Revoke at the last suspended root check, after provider
                // discovery but before the registry may claim or submit.
                let revoke = Result { try preferences.write(false) }
                await gate.open()
                try revoke.get()

                let response = await answer.value
                #expect(response.receipt?.outcome == .refused)
                #expect(response.receipt?.explanation
                        == AgentMessagingReceiptText.refusal(.answerHumanOnly))
                let replyPath = "/api/session/\(root.rawValue)/permission/per_secret/reply"
                #expect(try !f.service.events().contains {
                    $0.hasPrefix("interrupt:\(replyPath)")
                })
                // Revocation must not have consumed the one-time request code.
                try preferences.write(true)
                let retried = await local.agentMessagingRespond(to: .init(
                    identity: identity, operation: .answer(
                        target: AgentMessagingCatalogue.shortID(target.id),
                        requestID: "per_secret", answer: .allowOnce)))
                #expect(retried.receipt?.outcome == .submitted)
                #expect(try f.service.events().filter { $0 == "interrupt:\(replyPath)" }.count == 1)
            }
        } catch {
            preferences.close()
            throw error
        }
        preferences.close()
    }

    @Test func openCodeQuestionAnswerIgnoresThePermissionPreferenceGate() async throws {
        let root = HarnessSessionID("ses_root")
        let preferences = try MessagingPreferencesFixture(false)
        let form = """
        {"id":"frm_q","sessionID":"ses_root","title":"Questions","metadata":{"kind":"question"},"fields":[
          {"key":"q0","title":"Color","description":"Pick a color","type":"string",
           "options":[{"value":"Red","label":"Red"},{"value":"Blue","label":"Blue"}],"custom":true}
        ]}
        """
        let fixture = try await Self.make(mode: "wire", history: [root.rawValue],
            tuiTabs: [root.rawValue], tuiSelected: root.rawValue,
            activeSession: root.rawValue, sseHold: true, messaging: true,
            preferences: preferences.store, pendingForm: form)
        do {
            try await withFixture(fixture) { f in
                let target = try await createTUI(f, resume: root)
                let sender = try await f.host.create(.init(
                    executable: "/bin/sh", arguments: ["-c", "exec /bin/sleep 30"],
                    environment: ["ENV": "", "BASH_ENV": ""],
                    workingDirectory: f.service.root.path, title: "Sender", harness: .shell))
                let token = try #require(await f.local.agentMessagingToken(for: sender.id))
                let identity = AgentMessagingIdentity.terminal(
                    id: sender.id.rawValue.uuidString, credential: token)
                let answers = try #require(AgentMessagingQuestionAnswers(
                    fields: ["0": .text("Blue")]))
                let response = await f.local.agentMessagingRespond(to: .init(
                    identity: identity,
                    operation: .answer(
                        target: AgentMessagingCatalogue.shortID(target.id),
                        requestID: "frm_q", answer: .question(answers))))
                #expect(response.receipt?.outcome == .submitted,
                        "\(response.receipt?.explanation ?? "nil")")
                let replyPath = "/api/session/\(root.rawValue)/form/frm_q/reply"
                #expect(try f.service.events().filter {
                    $0 == "interrupt:\(replyPath)"
                }.count == 1)
            }
        } catch {
            preferences.close()
            throw error
        }
        preferences.close()
    }

    @Test func waitingQuestionNoticeReachesAnIdleOpenCodeManualSenderOnce() async throws {
        let root = HarnessSessionID("ses_root")
        let fixture = try await Self.make(mode: "wire", history: [root.rawValue],
            tuiTabs: [root.rawValue], tuiSelected: root.rawValue,
            activeSession: root.rawValue, sseTurn: true, sseHold: true,
            messaging: true)
        var stage = "createTUI"
        do {
        try await withFixture(fixture) { f in
            // A real OpenCode TUI sender, paused after its turn so the
            // provider reports it idle/completed.
            let sender = try await createTUI(f, resume: root)
            stage = "releaseSSE"
            f.service.releaseSSE()
            stage = "waitIdle"
            do {
                try await eventually(timeout: .seconds(10)) {
                    let agent = await session(f, sender.id)?.activity?.status.agent
                    return agent == .idle || agent == .completed
                }
            } catch {
                let agent = await session(f, sender.id)?.activity?.status.agent
                let events = (try? f.service.events()) ?? []
                Issue.record("waitIdle agent=\(String(describing: agent)) events=\(events.suffix(8))")
                throw error
            }
            let senderToken = try #require(await f.local.agentMessagingToken(for: sender.id))
            let senderIdentity = AgentMessagingIdentity.terminal(
                id: sender.id.rawValue.uuidString, credential: senderToken)

            // A managed Claude terminal whose structured question wait will
            // notify the last manual sender.
            let claudeExecutable = f.service.root.appendingPathComponent("claude")
            try Data("#!/bin/sh\nwhile IFS= read -r line; do :; done\n".utf8)
                .write(to: claudeExecutable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                                  ofItemAtPath: claudeExecutable.path)
            var claudeSpec = TerminalLaunchSpec(
                executable: "/bin/sh", environment: f.environment,
                workingDirectory: f.service.root.path, title: "Claude",
                harness: .claudeCode)
            claudeSpec.startup = HarnessStartup(harness: .claudeCode)
            let claude = try await f.host.create(claudeSpec)
            let claudeSessionID = HarnessSessionID(
                "00000000-0000-4000-8000-0000000000a1")
            let statusSocket = try #require(await f.local.statusIngressSocketForTesting())
            let permissionSocket = ClaudePermissionIngress.socketURL(
                statusSocketURL: statusSocket)
            let claudeToken = try #require(await f.local.agentMessagingToken(for: claude.id))
            stage = "waitSkill"
            try await eventually(timeout: .seconds(10)) {
                await f.local.agentMessagingSkillForTesting() != nil
            }

            func payload(_ event: String, _ extra: [String: Any]) -> Data {
                var object: [String: Any] = [
                    "session_id": claudeSessionID.rawValue,
                    "transcript_path": "/tmp/\(claudeSessionID.rawValue).jsonl",
                    "cwd": f.service.root.path,
                    "hook_event_name": event,
                ]
                for (key, value) in extra { object[key] = value }
                return try! JSONSerialization.data(
                    withJSONObject: object, options: [.sortedKeys])
            }
            try StatusIngressClient.send(StatusIngressMessage(
                terminalID: claude.id, source: .claudeCode,
                payload: payload("SessionStart", ["source": "startup"])),
                to: statusSocket, timeout: .milliseconds(500))
            try StatusIngressClient.send(StatusIngressMessage(
                terminalID: claude.id, source: .claudeCode,
                payload: payload("UserPromptSubmit",
                                 ["prompt": "Target work", "prompt_id": "p1"])),
                to: statusSocket, timeout: .milliseconds(500))
            stage = "waitClaudeWorking"
            try await eventually(timeout: .seconds(10)) {
                await f.host.sessions().first { $0.id == claude.id }?
                    .activity?.status.agent == .working
            }

            // The actual manual send records this idle OpenCode terminal as
            // the target's last manual sender.
            stage = "send"
            let sent = await f.local.agentMessagingRespond(to: .init(
                identity: senderIdentity,
                operation: .send(
                    target: AgentMessagingCatalogue.shortID(claude.id),
                    message: "please check this")))
            #expect(sent.receipt?.outcome == .queued)

            // A structured question wait notifies that exact sender through
            // the ordinary /synthetic route.
            let fd = try connectUnixSocket(permissionSocket)
            defer { close(fd) }
            try writeUnixFrame(ClaudePermissionIngress.Request(
                requestID: UUID(),
                envelope: StatusIngressMessage(
                    terminalID: claude.id, source: .claudeCode,
                    payload: payload("PermissionRequest", [
                        "prompt_id": "p1", "permission_mode": "default",
                        "tool_name": "AskUserQuestion",
                        "tool_input": ["questions": [[
                            "question": "Which color?", "header": "Color",
                            "options": [["label": "Red", "description": "Warm"],
                                        ["label": "Blue", "description": "Cool"]],
                            "multiSelect": false,
                        ]]],
                    ])),
                launchCredential: claudeToken), to: fd)
            stage = "questionFrame"
            let accepted = try readUnixFrame(fd, until: .now + .seconds(3))
            #expect(accepted.kind == .accepted)

            let peerPath = "/api/session/\(root.rawValue)/synthetic"
            let waitingID = AgentMessagingCatalogue.shortID(claude.id)
            stage = "waitNotice"
            do {
                try await eventually(timeout: .seconds(10)) {
                    try f.service.events().contains { event in
                        event.hasPrefix("peer-body:\(peerPath):")
                            && event.contains(waitingID)
                            && event.contains("Target work")
                            && event.contains("waiting")
                    }
                }
            } catch {
                let events = (try? f.service.events()) ?? []
                let senderState = await session(f, sender.id)?.activity?.status
                Issue.record("waitNotice events=\(events.suffix(12)) sender=\(String(describing: senderState))")
                throw error
            }
            #expect(try f.service.events().filter {
                $0 == "interrupt:\(peerPath)"
            }.count == 1)
            // No duplicate notice.
            try await Task.sleep(for: .milliseconds(300))
            #expect(try f.service.events().filter {
                $0 == "interrupt:\(peerPath)"
            }.count == 1)
        }
        } catch {
            Issue.record("notice stage=\(stage) error=\(error)")
            throw error
        }
    }

    private enum FixtureFailure: Error { case timeout, unavailable }
    private static let readOnlyReason = "This conversation is read-only; take control before continuing"

    private final class SwitchFixture {
        let service: OpenCodeServiceFixture
        let base: URL
        let environment: [String: String]
        let local: LocalTerminalHost
        let host: PersistentTerminalHost
        let store: SessionStore
        let remote: RemoteTerminalHost?
        private let server: HostRPCServer?
        let directoryFixture: HostDirectoryFixture?

        init(service: OpenCodeServiceFixture, base: URL, environment: [String: String],
             local: LocalTerminalHost, host: PersistentTerminalHost, store: SessionStore,
             remote: RemoteTerminalHost?, server: HostRPCServer?, directoryFixture: HostDirectoryFixture? = nil) {
            self.service = service; self.base = base; self.environment = environment
            self.local = local; self.host = host; self.store = store
            self.remote = remote; self.server = server
            self.directoryFixture = directoryFixture
        }

        func close() async {
            await remote?.disconnect()
            server?.stop()
            await host.shutdown()
            directoryFixture?.remove()
            try? FileManager.default.removeItem(at: base)
        }
    }

    /// A synthetic native v2 database proving the selected conversation root belongs to
    /// this project. The switch reuses the production managed-resume preflight.
    private static func makeHistoryDatabase(_ fixture: OpenCodeServiceFixture, sessions: [String]) throws -> URL {
        let url = fixture.root.appendingPathComponent("history.db")
        var database: OpaquePointer?
        guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else { throw FixtureFailure.unavailable }
        defer { sqlite3_close(database) }
        let schema = "CREATE TABLE session_v2(id TEXT PRIMARY KEY,parent_id TEXT,project_id TEXT,directory TEXT);"
        guard sqlite3_exec(database, schema, nil, nil, nil) == SQLITE_OK else { throw FixtureFailure.unavailable }
        for session in sessions {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database,
                "INSERT INTO session_v2 VALUES(?,NULL,'fixture-project',?)", -1, &statement, nil) == SQLITE_OK,
                let statement else { throw FixtureFailure.unavailable }
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_bind_text(statement, 1, session, -1, transient) == SQLITE_OK,
                  sqlite3_bind_text(statement, 2, fixture.root.path, -1, transient) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE else { throw FixtureFailure.unavailable }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    private static func make(
        mode: String = "ready", history: [String] = [], hookValid: Bool = true,
        tuiReport: Bool = true, tuiTabs: [String] = [], tuiSelected: String? = nil,
        activeSession: String? = nil, tuiReportDelay: Double = 0, rpc: Bool = false,
        tuiOutcome: Bool = false, tuiChild: String? = nil, tuiChildKnown: Bool = true,
        sseTurn: Bool = false, sseHold: Bool = false, sseTurnHold: Bool = false, contextFailID: String? = nil,
        commentInterval: Double? = nil, interruptHold: Bool = false,
        controlRejectKinds: [String] = [], managed: Bool = false, messaging: Bool = false,
        preferences: PreferencesStore? = nil, pendingForm: String? = nil,
        pendingPermission: String? = nil
    ) async throws -> SwitchFixture {
        let service = try OpenCodeServiceFixture.make(
            mode: mode, version: "2.2.5", tuiReport: tuiReport, tuiTabs: tuiTabs, tuiSelected: tuiSelected,
            activeSessionID: activeSession, tuiReportDelay: tuiReportDelay,
            tuiOutcome: tuiOutcome, tuiChild: tuiChild, tuiChildKnown: tuiChildKnown,
            sseTurn: sseTurn, sseTurnHold: sseTurnHold, sseHold: sseHold, contextFailID: contextFailID,
            commentInterval: commentInterval, interruptHold: interruptHold,
            controlRejectKinds: controlRejectKinds,
            pendingForm: pendingForm, pendingPermission: pendingPermission
        )
        let historyURL = history.isEmpty ? nil : try makeHistoryDatabase(service, sessions: history)
        let systemDirectory = service.root.appendingPathComponent("system")
        var environment = service.environment
        environment.removeValue(forKey: "OPENCODE_CLI_CONFIG_CONTENT")
        environment["PATH"] = service.root.path + ":/usr/bin:/bin"
        if let historyURL { environment["OPENCODE_DB"] = historyURL.path }
        let base = URL(fileURLWithPath: "/private/tmp/mh11-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let directoryFixture = try managed ? HostDirectoryFixture() : nil
        let managedBuild = try directoryFixture?.key()
        let storeDirectory = try managedBuild.map {
            try HostServicePaths.managedCatalogueDirectory(namespace: HostDeploymentNamespace.production, build: $0, base: base)
        } ?? base.appendingPathComponent("db")
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var hook: URL?
        if hookValid {
            var root = URL(fileURLWithPath: #filePath)
            for _ in 0..<5 { root.deleteLastPathComponent() }
            hook = root.appendingPathComponent(".build/debug/muxhaven-hook")
        }
        let generation = UUID()
        let local = LocalTerminalHost(
            configuration: HostConfiguration(hookExecutable: hook, shellIntegration: false,
                                             agentMessaging: messaging, runtimeBase: base),
            monitorSession: .shared,
            generation: generation,
            environment: environment,
            loginShell: "/bin/sh",
            loginEnvironmentCapture: { _, _, _ in throw FixtureFailure.unavailable },
            captureOpenCodeService: { runtime, captureEnvironment, directory in
                try OpenCodeServiceSnapshot.capture(
                    runtime: runtime, environment: captureEnvironment, workingDirectory: directory,
                    until: .now + .seconds(2),
                    systemDirectory: systemDirectory,
                    preferenceSources: []
                )
            },
            preferences: preferences
        )
        let store = try SessionStore(directory: storeDirectory, managed: managed,
            namespace: directoryFixture?.namespace)
        let policy: ManagedHostPolicy?
        if let directoryFixture, let managedBuild {
            let directory = try directoryFixture.store()
            let runtime = directoryFixture.runtime(key: managedBuild, hostID: store.hostID)
            try await directory.register(runtime)
            try await directory.activate(runtime.key, order: directoryFixture.order(), expectedRevision: 0, explicit: true)
            policy = ManagedHostPolicy(directory: directory, build: runtime.key,
                reference: .init(hostID: store.hostID, generation: generation), catalogueBase: base)
            try await policy?.publishExecutingGeneration()
        } else { policy = nil }
        let host = try PersistentTerminalHost(local: local, store: store, generation: generation,
            policy: policy, recoveryValidator: { _, _ in })
        do {
            if rpc {
                let paths = try HostServicePaths(namespace: "rpc", base: base)
                let server = HostRPCServer(host: host, paths: paths)
                try server.start()
                let remote = RemoteTerminalHost(paths: paths)
                return SwitchFixture(service: service, base: base, environment: environment,
                    local: local, host: host, store: store, remote: remote, server: server,
                    directoryFixture: directoryFixture)
            }
            return SwitchFixture(service: service, base: base, environment: environment,
                local: local, host: host, store: store, remote: nil, server: nil,
                directoryFixture: directoryFixture)
        } catch {
            await host.shutdown()
            try? FileManager.default.removeItem(at: base)
            throw error
        }
    }

    private func withFixture(_ fixture: SwitchFixture,
                             _ body: (SwitchFixture) async throws -> Void) async throws {
        do { try await body(fixture) }
        catch { await fixture.close(); throw error }
        await fixture.close()
    }

    @Test(arguments: [false, true])
    func managedReplacementRepairsPublicationWithoutRespawn(crashGap: Bool) async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", managed: true)
        try await withFixture(fixture) { f in
            let source = try await createTUI(f)
            let recordID = try #require(source.recordID)
            let policy = try #require(f.host.policy)
            let original = try #require(await policy.route(recordID: recordID))
            let operationID = UUID()
            if crashGap {
                await f.host.setManagedSurfacePublicationBarrierForTesting { _ in throw FixtureFailure.unavailable }
                await #expect(throws: (any Error).self) {
                    _ = try await f.host.switchSurface(source.id, to: .conversation, operationID: operationID, draft: nil)
                }
                let pending = try #require(await policy.surfaceReplacement(operationID))
                #expect(pending.phase == .committed)
                #expect(try f.store.record(id: recordID)?.terminal.id == source.id)
                #expect(await f.host.sessions().first { $0.recordID == recordID }?.process == .unavailable)
                await f.host.setManagedSurfacePublicationBarrierForTesting(nil)
            }
            let replacement = try await f.host.switchSurface(source.id, to: .conversation,
                operationID: operationID, draft: nil)
            #expect(replacement.id != source.id)
            #expect(replacement.recordID == recordID)
            #expect(replacement.surface == .conversation)
            let state = try #require(await policy.surfaceReplacement(operationID))
            #expect(state.phase == .completed)
            let route = try #require(await policy.route(recordID: recordID))
            #expect(route == state.request.replacementRoute)
            #expect(route.revision == original.revision + 1)
            #expect(try f.store.recordForRoute(route).terminal.id == replacement.id)
            #expect(try f.store.hasObservedProcessEnd(recordID: recordID, terminalID: source.id,
                host: original.current.host))
            let count = await f.local.sessions().count
            #expect(try await f.host.switchSurface(source.id, to: .conversation,
                operationID: operationID, draft: nil).id == replacement.id)
            #expect(await f.local.sessions().count == count)
            await #expect(throws: (any Error).self) {
                _ = try await f.host.switchSurface(source.id, to: .conversation,
                    operationID: operationID, draft: "changed")
            }
            #expect(try f.service.events().filter { $0 == "start" }.count == 1)
            #expect(await f.local.retirementObstruction() != nil)
            try await f.host.terminate(replacement.id)
            #expect(try !f.store.hasObservedProcessEnd(recordID: recordID,
                terminalID: replacement.id, host: route.current.host))
            #expect(try await policy.attemptState(recordID: recordID,
                terminalID: replacement.id)?.outcome == .ended)
        }
    }

    @Test(arguments: ["normal", "catalogue", "retry"])
    func managedSwitchMissingSavedConfigurationReleasesReservationAndKeepsSource(repair: String) async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", managed: true)
        try await withFixture(fixture) { f in
            let configuration = f.service.root.appendingPathComponent("selected-opencode.json")
            try Data("{}".utf8).write(to: configuration)
            let reference = OpenCodeConfigurationReference(name: "fixture", path: configuration.path)
            let source = try await createTUI(f, configuration: reference)
            let directory = try #require(f.directoryFixture).store()
            let baseline = try await directory.capacityCount()
            let baselineSessions = await f.local.sessions().count
            try FileManager.default.removeItem(at: configuration)
            let policy = try #require(f.host.policy)
            let catalogue = try HostServicePaths.managedCatalogueDirectory(namespace: HostDeploymentNamespace.production,
                build: policy.build, base: f.base).appendingPathComponent("sessions.sqlite")
            var database: OpaquePointer?
            guard sqlite3_open(catalogue.path, &database) == SQLITE_OK, let database else { throw FixtureFailure.unavailable }
            defer { sqlite3_close(database) }
            if repair != "normal" {
                #expect(sqlite3_exec(database, """
                    CREATE TRIGGER lose_abort BEFORE UPDATE OF phase ON surface_replacement_attempts
                    WHEN NEW.phase = 'aborted' BEGIN SELECT RAISE(ABORT, 'lost local acknowledgement'); END;
                    """, nil, nil, nil) == SQLITE_OK)
            }
            let operationID = UUID()
            await #expect(throws: (any Error).self) {
                _ = try await f.host.switchSurface(
                    source.id, to: .conversation, operationID: operationID, draft: nil)
            }
            // Configuration validation now precedes the durable start intent, so
            // the reservation is provably unused and is released rather than kept
            // charged behind an unknown start.
            #expect(try await directory.surfaceReplacement(operationID)?.phase == .aborted)
            if repair != "normal" {
                #expect(try f.store.surfaceReplacementAttempt(operationID)?.phase == .reserved)
                #expect(sqlite3_exec(database, "DROP TRIGGER lose_abort", nil, nil, nil) == SQLITE_OK)
                if repair == "catalogue" {
                    let host = f.host, store = f.store
                    try await eventually {
                        _ = await host.sessions()
                        return try store.surfaceReplacementAttempt(operationID)?.phase == .aborted
                    }
                }
                await #expect(throws: HostLifecycleIssue.targetOutcomeUnknown) {
                    _ = try await f.host.switchSurface(source.id, to: .conversation, operationID: operationID, draft: nil)
                }
            }
            #expect(try f.store.surfaceReplacementAttempt(operationID)?.phase == .aborted)
            let aborted = try #require(await directory.surfaceReplacement(operationID))
            #expect(await !f.host.pendingInitialPublication.contains(aborted.request.replacementID))
            #expect(await !f.host.pendingSurfacePublications.contains(aborted.request.source.recordID))
            #expect(try f.store.pendingSurfaceReplacementCount() == 0)
            #expect(try await directory.capacityCount() == baseline)
            #expect(await session(f, source.id)?.process.isLive == true)
            #expect(await f.local.sessions().count == baselineSessions)
            // The same source is still usable once the saved configuration returns.
            try Data("{}".utf8).write(to: configuration)
            let replacement = try await f.host.switchSurface(
                source.id, to: .conversation, operationID: UUID(), draft: nil)
            #expect(replacement.id != source.id)
            #expect(replacement.recordID == source.recordID)
            #expect(replacement.surface == .conversation)
            #expect(try await directory.capacityCount() == baseline)
            #expect(try f.service.events().filter { $0 == "start" }.count == 1)
        }
    }

    @Test func managedCommittedSurfacePublicationRepairsThroughFacadeWithoutRespawn() async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", managed: true)
        try await withFixture(fixture) { f in
            let source = try await createTUI(f)
            let recordID = try #require(source.recordID)
            let policy = try #require(f.host.policy)
            let directory = try #require(f.directoryFixture).store()
            let build = try #require(try await directory.snapshot().active)
            let identity = RuntimeBuildIdentity(version: "fixture", build: "1",
                hostBuild: HostBuildIdentity(key: build, inputsSchema: 1))
            let paths = try HostServicePaths(namespace: "rpc", base: f.base)
            let server = HostRPCServer(host: f.host, paths: paths, buildIdentity: identity)
            try server.start()
            defer { server.stop() }
            let remote = RemoteTerminalHost(paths: paths,
                ensureService: { throw TerminalHostError.notRunning })
            let facade = MultiplexedTerminalHost(
                directory: directory, catalogueBase: f.base, connect: { _ in remote })
            let attachment = try await remote.attach(source.id)
            withExtendedLifetime(attachment) {}
            let operationID = UUID()
            // Fail the catalogue publication once, after the directory CAS committed
            // the route. The source row remains current only in the stale catalogue.
            await f.host.setManagedSurfacePublicationBarrierForTesting { _ in
                throw FixtureFailure.unavailable
            }
            await #expect(throws: (any Error).self) {
                _ = try await facade.switchSurface(
                    source.id, to: .conversation, operationID: operationID, draft: nil)
            }
            let committed = try #require(await policy.surfaceReplacement(operationID))
            #expect(committed.phase == .committed)
            let route = try #require(await policy.route(recordID: recordID))
            #expect(route == committed.request.replacementRoute)
            #expect(try f.store.record(id: recordID)?.terminal.id == source.id)
            await f.host.setManagedSurfacePublicationBarrierForTesting(nil)
            // A normal catalogue read is the reconciliation point. The exact owner
            // must finish the recorded operation without a second switch request.
            try await eventually {
                let rows = await facade.sessions()
                guard let current = rows.first(where: { $0.recordID == recordID }),
                      current.id == committed.request.replacementID, current.process.isLive else {
                    return false
                }
                return try await policy.surfaceReplacement(operationID)?.phase == .completed
            }
            #expect(try await policy.route(recordID: recordID) == route)
            let catalogue = try #require(await facade.sessionCatalogue())
            #expect(catalogue.sessions.first { $0.recordID == recordID }?.id
                == committed.request.replacementID)
            // The same recorded operation and superseded source ID remain a valid
            // idempotent facade retry, but never launch or paste again.
            let replacement = try await facade.switchSurface(
                source.id, to: .conversation, operationID: operationID, draft: nil)
            #expect(replacement.id == committed.request.replacementID)
            #expect(replacement.recordID == recordID)
            #expect(try await policy.surfaceReplacement(operationID)?.phase == .completed)
            #expect(try await policy.route(recordID: recordID) == route)
            #expect(try f.store.record(id: recordID)?.terminal.id == replacement.id)
            #expect(try f.store.pendingSurfaceReplacementCount() == 0)
            #expect(try await directory.capacityCount() == 1)
            #expect(try await policy.attemptState(recordID: recordID,
                terminalID: source.id)?.outcome == .ended)
            #expect(try f.service.events().filter { $0 == "start" }.count == 1)
            #expect(try f.service.events().filter { $0.hasPrefix("tui-argv:") }.count == 1)
            #expect(try !f.service.events().contains { $0.hasPrefix("tui-input:") })
            #expect(await f.local.surfaceSession(source.id)?.process.isLive != true)
            // The old source remains refused for every ordinary attachment route.
            await #expect(throws: (any Error).self) {
                _ = try await facade.attachConversation(source.id)
            }
            await remote.disconnect()
        }
    }

    @Test func managedPublishedSurfaceRepairRetainsOwnershipAcrossPruning() async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", managed: true)
        try await withFixture(fixture) { f in
            let source = try await createTUI(f)
            let recordID = try #require(source.recordID)
            let policy = try #require(f.host.policy)
            let operationID = UUID()
            let fault = SequentialBarrier(failOn: 2)
            // The first publication succeeds. The second seam is after the
            // catalogue write and before live-owner/source release.
            await f.host.setManagedSurfacePublicationBarrierForTesting { _ in
                try await fault.invoke()
            }
            await #expect(throws: (any Error).self) {
                _ = try await f.host.switchSurface(
                    source.id, to: .conversation, operationID: operationID, draft: nil)
            }
            await f.host.setManagedSurfacePublicationBarrierForTesting(nil)
            let published = try #require(try f.store.surfaceReplacementAttempt(operationID))
            #expect(published.phase == .published)
            let committed = try #require(await policy.surfaceReplacement(operationID))
            #expect(committed.phase == .committed)
            let route = try #require(await policy.route(recordID: recordID))
            #expect(route == committed.request.replacementRoute)
            #expect(try f.store.record(id: recordID)?.terminal.id == published.request.replacementID)
            #expect(await f.local.sessions().first { $0.id == source.id }?.process.isLive == true)

            // A catalogue read starts the repair. Hold it after its non-live
            // publication, age the operation beyond the shared cache cutoff, and
            // begin another switch. Pruning must not steal the repair ownership.
            let gate = ReviewGate()
            await f.host.setManagedSurfacePublicationBarrierForTesting { _ in await gate.pauseOnce() }
            _ = await f.host.sessions()
            await gate.waitForArrival()
            #expect(await f.host.operations[operationID] != nil)
            #expect(await f.host.switchOperations[recordID] == operationID)
            #expect(await f.host.switchContexts[operationID] != nil)
            await f.host.setSurfaceOperationDateForTesting(operationID,
                at: Date(timeIntervalSinceNow: -200))
            _ = try? await f.host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
            #expect(await f.host.operations[operationID] != nil)
            #expect(await f.host.switchOperations[recordID] == operationID)
            await gate.release()
            try await eventually {
                await f.host.sessions()
                return try await policy.surfaceReplacement(operationID)?.phase == .completed
            }
            #expect(try await policy.route(recordID: recordID) == route)
            #expect(try f.store.record(id: recordID)?.terminal.id == published.request.replacementID)
            let directory = try #require(f.directoryFixture).store()
            #expect(try await directory.capacityCount() == 1)
            #expect(try f.service.events().filter { $0 == "start" }.count == 1)
            #expect(try f.service.events().filter { $0.hasPrefix("tui-argv:") }.count == 1)
            #expect(try !f.service.events().contains { $0.hasPrefix("tui-input:") })
            #expect(await f.local.surfaceSession(source.id)?.process.isLive != true)
        }
    }

    private actor SequentialBarrier {
        private let failOn: Int
        private var calls = 0

        init(failOn: Int) { self.failOn = failOn }

        func invoke() throws {
            calls += 1
            if calls == failOn { throw FixtureFailure.unavailable }
        }
    }

    private actor ReviewGate {
        private var entered = false
        private var released = false
        private var arrival: [CheckedContinuation<Void, Never>] = []
        private var resume: CheckedContinuation<Void, Never>?

        func pauseOnce() async {
            guard !entered else { return }
            entered = true
            arrival.forEach { $0.resume() }; arrival.removeAll()
            guard !released else { return }
            await withCheckedContinuation { resume = $0 }
        }

        func waitForArrival() async {
            guard !entered else { return }
            await withCheckedContinuation { arrival.append($0) }
        }

        func release() { released = true; resume?.resume(); resume = nil }

        func skip() {
            entered = true
            arrival.forEach { $0.resume() }; arrival.removeAll()
            release()
        }
    }

    @Test func delayedConversationPublicationCannotInvalidateCommittedReplacementContext() async throws {
        let fixture = try await Self.make(history: ["ses-a", "ses-b"],
            tuiTabs: ["ses-a", "ses-b"], tuiSelected: "ses-a", managed: true)
        try await withFixture(fixture) { f in
            let oldPublication = ReviewGate(), afterCAS = ReviewGate(), applied = ReviewGate()
            do {
                let source = try await f.host.createConversation(.init(workingDirectory: f.service.root.path))
                let attachment = try await f.local.attachConversation(source.id)
                try await eventually { await f.local.sessions().first { $0.id == source.id }?.openCodeNativeTabs?.snapshot.complete == true }
                await f.host.setManagedPublicationBarrierForTesting { await oldPublication.pauseOnce() }
                for operation in [OpenCodeTabOperation.open(HarnessSessionID("ses-a")),
                                  .open(HarnessSessionID("ses-b")), .select(HarnessSessionID("ses-a"))] {
                    let state = try #require(await f.local.sessions().first { $0.id == source.id }?.openCodeNativeTabs)
                    try await f.local.performOpenCodeTabOperation(source.id, attachmentID: attachment.id,
                        bridgeID: state.bridgeID, layoutGeneration: state.snapshot.layoutGeneration, operation: operation)
                    try await eventually {
                        guard let current = await f.local.sessions().first(where: { $0.id == source.id })?.openCodeNativeTabs else { return false }
                        return current.snapshot.complete && current.snapshot.layoutGeneration > state.snapshot.layoutGeneration
                    }
                    await oldPublication.waitForArrival()
                }
                let recordID = try #require(source.recordID)
                let context = try await f.host.reviewForUpgrade(recordID: recordID, restoration: nil)
                guard case .openCodeConversation(let restoration) = context.restoration else {
                    throw FixtureFailure.unavailable
                }
                #expect(restoration.tabs == ["ses-a", "ses-b"].map(HarnessSessionID.init))
                #expect(restoration.selected == HarnessSessionID("ses-a"))
                let operationID = UUID(), host = f.host
                await host.setManagedSurfacePublicationBarrierForTesting { _ in await afterCAS.pauseOnce() }
                let switching = Task {
                    do { return try await host.switchSurface(source.id, to: .tui,
                        operationID: operationID, draft: "one draft") }
                    catch { await afterCAS.skip(); throw error }
                }
                await afterCAS.waitForArrival()
                let policy = try #require(host.policy)
                guard try await policy.surfaceReplacement(operationID)?.phase == .committed else {
                    await oldPublication.release(); await applied.release()
                    _ = try await switching.value
                    throw FixtureFailure.unavailable
                }
                let revision = try f.store.upgradeContextRevision(recordID: recordID)
                await host.setManagedPublicationCompletionBarrierForTesting { await applied.pauseOnce() }
                await oldPublication.release()
                await applied.waitForArrival()
                #expect(try f.store.upgradeContextRevision(recordID: recordID) == revision)
                #expect(try f.store.record(id: recordID)?.terminal.openCodeConversationTabs == restoration.tabs)
                #expect(try f.store.record(id: recordID)?.terminal.openCodeConversationSelected == restoration.selected)
                await applied.release()
                await afterCAS.release()
                let first = try await switching.value
                await host.setManagedSurfacePublicationBarrierForTesting(nil)
                let replacement = try await host.switchSurface(source.id, to: .tui,
                    operationID: operationID, draft: "one draft")
                #expect(replacement.id == first.id)
                #expect(try await policy.surfaceReplacement(operationID)?.phase == .completed)
                #expect(try f.store.record(id: recordID)?.terminal.id == replacement.id)
                #expect(try f.service.events().filter { $0.hasPrefix("tui-argv:") }.count == 1)
            } catch {
                await oldPublication.release(); await afterCAS.release(); await applied.release()
                throw error
            }
        }
    }

    @Test func refusedOverlapReservationDoesNotPoisonCatalogueOrNextSwitch() async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", managed: true)
        try await withFixture(fixture) { f in
            let source = try await createTUI(f)
            let policy = try #require(f.host.policy)
            let directory = try #require(f.directoryFixture).store()
            let revision = try await directory.snapshot().revision
            var allocations: [HostAllocation] = []
            for _ in 0..<31 {
                let allocation = HostAllocation(id: UUID(), recordID: SessionRecordID(),
                    terminalID: TerminalSessionID(), build: policy.build, activationRevision: revision)
                try await directory.reserveCreate(allocation)
                allocations.append(allocation)
            }
            let operationID = UUID()
            await #expect(throws: (any Error).self) {
                _ = try await f.host.switchSurface(source.id, to: .conversation, operationID: operationID, draft: nil)
            }
            #expect(try await directory.surfaceReplacement(operationID) == nil)
            #expect(try f.store.surfaceReplacementAttempt(operationID)?.phase == .aborted)
            #expect(try f.store.pendingSurfaceReplacementCount() == 0)
            #expect(try f.service.events().filter { $0.hasPrefix("tui-argv:") }.count == 1)
            try await directory.recordAllocationOutcome(id: allocations[0].id, outcome: .ended)
            let replacement = try await f.host.switchSurface(source.id, to: .conversation,
                operationID: UUID(), draft: nil)
            #expect(replacement.id != source.id)
            #expect(try f.store.pendingSurfaceReplacementCount() == 0)
            #expect(try f.service.events().filter { $0 == "start" }.count == 1)
        }
    }

    @Test(arguments: [false, true])
    func replacementRepairNeverPublishesRunningBeforeLiveAuthority(historical: Bool) async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", managed: true)
        try await withFixture(fixture) { f in
            let source = try await createTUI(f)
            let recordID = try #require(source.recordID), operationID = UUID()
            await f.host.setManagedSurfacePublicationBarrierForTesting { _ in throw FixtureFailure.unavailable }
            await #expect(throws: (any Error).self) {
                _ = try await f.host.switchSurface(source.id, to: .conversation, operationID: operationID, draft: nil)
            }
            let policy = try #require(f.host.policy)
            let state = try #require(await policy.surfaceReplacement(operationID))
            #expect(state.phase == .committed)
            let catalogue = try SessionStore(directory: HostServicePaths.managedCatalogueDirectory(
                namespace: try #require(f.directoryFixture).namespace, build: policy.build, base: f.base),
                managed: true, namespace: try #require(f.directoryFixture).namespace)
            let services = try #require(await f.local.openCodeServicesForTesting())
            let ticket = try await f.local.conversationServiceTicket(state.request.replacementID)
            let repairHost: PersistentTerminalHost
            if historical {
                await f.host.shutdown()
                let generation = UUID()
                let directory = try #require(f.directoryFixture).store()
                let currentPolicy = ManagedHostPolicy(directory: directory, build: policy.build,
                    reference: .init(hostID: f.store.hostID, generation: generation), catalogueBase: f.base)
                try await currentPolicy.publishExecutingGeneration()
                let local = LocalTerminalHost(configuration: HostConfiguration(shellIntegration: false, runtimeBase: f.base),
                    monitorSession: .shared, generation: generation, environment: f.environment)
                repairHost = try PersistentTerminalHost(local: local, store: f.store,
                    generation: generation, policy: currentPolicy, recoveryValidator: { _, _ in })
            } else { repairHost = f.host }
            let gate = ReviewGate()
            await repairHost.setManagedSurfacePublicationBarrierForTesting { _ in
                await gate.pauseOnce()
                if historical { throw FixtureFailure.unavailable }
                // Invalidate the exact service authority while Local still has
                // its running client. The real ticket check must now fail.
                try await services.release(ticket)
            }
            let repairing = Task {
                do { return try await repairHost.switchSurface(source.id, to: .conversation,
                    operationID: operationID, draft: nil) }
                catch { await gate.skip(); throw error }
            }
            await gate.waitForArrival()
            if !historical {
                let applied = ReviewGate()
                await repairHost.setManagedPublicationCompletionBarrierForTesting { await applied.pauseOnce() }
                await f.local.flushSessionPublicationsForTesting()
                await applied.waitForArrival()
                #expect(try catalogue.record(id: recordID)?.terminal.process.isLive == false)
                await applied.release()
            }
            let during = try #require(try catalogue.record(id: recordID))
            #expect(during.terminal.id == state.request.replacementID)
            #expect(during.generation == state.request.replacementRoute.current.host.generation)
            #expect(during.terminal.id != state.request.replacementID || !during.terminal.process.isLive)
            await gate.release()
            if case .success = await repairing.result { Issue.record("Missing service authority must refuse live repair") }
            let after = try #require(try catalogue.record(id: recordID))
            #expect(after.terminal.id == state.request.replacementID)
            #expect(after.terminal.id != state.request.replacementID || !after.terminal.process.isLive)
            if historical { await repairHost.shutdown() }
            #expect(try f.service.events().filter { $0 == "start" }.count == 1)
        }
    }

    @Test(arguments: [false, true])
    func uncertainReservationNeverClearsExactCatalogueObstruction(readError: Bool) async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", managed: true)
        try await withFixture(fixture) { f in
            let source = try await createTUI(f)
            let policy = try #require(f.host.policy)
            let directoryFixture = try #require(f.directoryFixture)
            let operationID = UUID()
            await f.host.setManagedSurfaceReservationBarrierForTesting { request in
                _ = try await policy.recordSurfaceReplacementStartIntent(request)
                if readError { try directoryFixture.executeSQL("ALTER TABLE surface_replacements RENAME TO held_replacements") }
                throw FixtureFailure.unavailable
            }
            await #expect(throws: (any Error).self) {
                _ = try await f.host.switchSurface(source.id, to: .conversation, operationID: operationID, draft: nil)
            }
            if readError { try directoryFixture.executeSQL("ALTER TABLE held_replacements RENAME TO surface_replacements") }
            await f.host.setManagedSurfaceReservationBarrierForTesting(nil)
            #expect(try f.store.surfaceReplacementAttempt(operationID)?.phase == .reserved)
            #expect(try f.store.pendingSurfaceReplacementCount() == 1)
            #expect(try await policy.surfaceReplacement(operationID)?.phase == .reserved)
            let retained = try #require(try f.store.surfaceReplacementAttempt(operationID))
            #expect(try await policy.attemptState(recordID: retained.request.source.recordID,
                terminalID: retained.request.replacementID)?.outcome == .unknown)
            await #expect(throws: (any Error).self) {
                _ = try await f.host.switchSurface(source.id, to: .conversation, operationID: UUID(), draft: nil)
            }
            #expect(try f.store.surfaceReplacementAttempt(operationID)?.phase == .reserved)
            #expect(try f.service.events().filter { $0 == "start" }.count == 1)
        }
    }

    @Test(arguments: [false, true])
    func managedConversationUpgradeStopsExactClientAndImportsConversationNotPTY(reviewedRecovery: Bool) async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", managed: true)
        try await withFixture(fixture) { f in
            let sourceTUI = try await createTUI(f)
            let source = try await f.host.switchSurface(sourceTUI.id, to: .conversation, operationID: UUID(), draft: nil)
            let recordID = try #require(source.recordID)
            let directoryFixture = try #require(f.directoryFixture)
            let directory = try directoryFixture.store()
            let sourcePolicy = try #require(f.host.policy)
            let route = try #require(await sourcePolicy.route(recordID: recordID))
            if reviewedRecovery { try await f.host.terminate(source.id) }
            let context = try await f.host.reviewForUpgrade(recordID: recordID, restoration: nil)
            guard case .openCodeConversation(let restoration) = context.restoration else {
                Issue.record("Conversation review must retain its execution kind")
                return
            }
            let targetGeneration = UUID()
            let targetKey = try directoryFixture.key()
            let targetCatalogue = try HostServicePaths.managedCatalogueDirectory(namespace: directoryFixture.namespace,
                build: targetKey, base: f.base)
            let targetStore = try SessionStore(directory: targetCatalogue, managed: true,
                namespace: directoryFixture.namespace)
            let targetRuntime = directoryFixture.runtime(key: targetKey, hostID: targetStore.hostID)
            try await directory.register(targetRuntime)
            let targetPolicy = ManagedHostPolicy(directory: directory, build: targetRuntime.key,
                reference: .init(hostID: targetStore.hostID, generation: targetGeneration), catalogueBase: f.base)
            try await targetPolicy.publishExecutingGeneration()
            try await directory.activate(targetRuntime.key, order: directoryFixture.order(build: 2),
                expectedRevision: try await directory.snapshot().revision, explicit: true)
            let plan = HostUpgradePlan(id: UUID(), route: route, target: targetRuntime.key, context: context)
            let authorization: HostRecreateAuthorization
            if reviewedRecovery {
                let retained = try #require(try f.store.confirmedConversationEnd(recordID: recordID, terminal: route.current))
                #expect(retained.identity.purpose == .userEnd)
                let review = HostRecoveryReview(id: plan.id, route: route, context: context,
                    observedOwner: route.current.host, reason: .userEnded)
                try await directory.reserveRecovery(review)
                authorization = .reviewedRecovery(review)
            } else {
            try await directory.reserveUpgrade(plan)
            try await directory.advance(HostUpgradeStatus(id: plan.id, phase: .endingSource, source: route.current,
                target: nil, issue: nil), expected: .prepared)
            _ = try await directory.admitSourceEnd(plan)
            let receipt = try await f.host.endForUpgrade(plan)
            let stop = try #require(receipt.conversationStop)
            #expect(stop.identity.purpose == .upgrade)
            #expect(stop.identity.terminal == route.current)
            #expect(stop.identity.ticket.hostGeneration == f.host.generation)
            #expect(try !f.store.hasObservedProcessEnd(recordID: recordID, terminalID: source.id, host: route.current.host))
            #expect(try await f.host.endForUpgrade(plan) == receipt)
            try await directory.advance(HostUpgradeStatus(id: plan.id, phase: .sourceEnded, source: route.current,
                target: nil, issue: nil), expected: .endingSource)
                authorization = .ended(receipt)
            }
            let system = f.service.root.appendingPathComponent("system")
            let targetLocal = LocalTerminalHost(configuration: HostConfiguration(shellIntegration: false, runtimeBase: f.base),
                monitorSession: .shared, generation: targetGeneration, environment: f.environment, loginShell: "/bin/sh",
                loginEnvironmentCapture: { _, _, _ in throw FixtureFailure.unavailable },
                captureOpenCodeService: { runtime, environment, directory in
                    try OpenCodeServiceSnapshot.capture(runtime: runtime, environment: environment,
                        workingDirectory: directory, until: .now + .seconds(2), systemDirectory: system, preferenceSources: [])
                })
            let targetHost = try PersistentTerminalHost(local: targetLocal, store: targetStore,
                generation: targetGeneration, policy: targetPolicy, recoveryValidator: { _, _ in })
            do {
                let status = try await targetHost.importForUpgrade(authorization, operationID: plan.id)
                #expect(status.phase == .committed)
                let importedID = try #require(status.target?.terminalID)
                let imported = try #require(await targetHost.sessions().first { $0.id == importedID })
                #expect(imported.recordID == recordID)
                #expect(imported.id != source.id)
                #expect(imported.surface == .conversation)
                #expect(imported.openCodeConversationTabs == restoration.tabs)
                #expect(imported.openCodeConversationSelected == restoration.selected)
                await #expect(throws: TerminalHostError.notRunning) { _ = try await targetLocal.attach(importedID) }
                #expect(try f.service.events().filter { $0.hasPrefix("tui-argv:") }.count == 1)
            } catch { await targetHost.shutdown(); throw error }
            await targetHost.shutdown()
        }
    }

    @Test(arguments: [OpenCodeSurface.tui, .conversation], [false, true])
    func managedPostcommitCancellationJoinsExactSuccessor(target: OpenCodeSurface, end: Bool) async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", managed: true)
        try await withFixture(fixture) { f in
            let tui = try await createTUI(f)
            let source = target == .conversation ? tui : try await f.host.switchSurface(tui.id,
                to: .conversation, operationID: UUID(), draft: nil)
            let recordID = try #require(source.recordID), operationID = UUID()
            let policy = try #require(f.host.policy), host = f.host, store = f.store
            let sourceTicket = source.surface == .conversation ? try await f.local.conversationServiceTicket(source.id) : nil
            let gate = ReviewGate()
            await host.setManagedSurfacePublicationBarrierForTesting { replacementID in
                // The first seam is after CAS only; pause at the second, after
                // durable non-live catalogue publication and before live authority.
                if try store.record(id: recordID)?.terminal.id == replacementID { await gate.pauseOnce() }
            }
            let switching = Task {
                do { return try await host.switchSurface(source.id, to: target, operationID: operationID, draft: nil) }
                catch { await gate.skip(); throw error }
            }
            await gate.waitForArrival()
            let ending: Task<Void, any Error>?
            if end {
                ending = Task { try await host.terminate(source.id) }
                do { try await eventually { await host.endingRecords.contains(recordID) } }
                catch {
                    await gate.release(); _ = await switching.result; _ = await ending?.result
                    throw error
                }
            } else { ending = nil; switching.cancel() }
            await gate.release()
            let switchResult = await switching.result
            if let ending {
                if case .failure(let error) = await ending.result { Issue.record("Postcommit End failed: \(error)") }
            }
            if case .failure(let error) = switchResult { Issue.record("Committed switch was abandoned: \(error)") }
            let state = try #require(await policy.surfaceReplacement(operationID))
            #expect(state.phase == .completed)
            #expect(state.cleanup != nil)
            if let sourceTicket {
                guard case .conversation(let receipt, .confirmed)? = state.cleanup else { throw FixtureFailure.unavailable }
                #expect(receipt.identity.ticket == sourceTicket)
                #expect(receipt.identity.purpose == .replacementRelease)
                #expect(receipt.identity.operationID == operationID)
                #expect(receipt.identity.terminal == state.request.source.current)
                #expect(try !store.hasObservedProcessEnd(recordID: recordID, terminalID: source.id,
                    host: policy.reference))
            } else {
                #expect(try store.hasObservedProcessEnd(recordID: recordID, terminalID: source.id,
                    host: policy.reference))
            }
            let route = try #require(await policy.route(recordID: recordID))
            #expect(route == state.request.replacementRoute)
            #expect(route.current.host == policy.reference)
            #expect(try f.store.record(id: recordID)?.terminal.id == route.current.terminalID)
            #expect(try f.store.pendingSurfaceReplacementCount() == 0)
            #expect(try await host.switchSurface(source.id, to: target, operationID: operationID, draft: nil).id == route.current.terminalID)
            #expect(try await policy.attemptState(recordID: recordID, terminalID: source.id)?.outcome == .ended)
            if !end { try await host.terminate(route.current.terminalID) }
            if target == .conversation {
                #expect(try await policy.attemptState(recordID: recordID,
                    terminalID: route.current.terminalID)?.outcome == .ended)
            } else {
                #expect(try store.hasObservedProcessEnd(recordID: recordID,
                    terminalID: route.current.terminalID, host: route.current.host))
                #expect(try store.attemptCleanup(recordID: recordID,
                    terminalID: route.current.terminalID, host: route.current.host) == .confirmed)
            }
            #expect(try await policy.attemptState(recordID: recordID,
                terminalID: route.current.terminalID)?.outcome == .ended)
            let directory = try #require(f.directoryFixture).store()
            #expect(try await directory.capacityCount() == 0)
            #expect(try await directory.readAttemptEndIntent(terminalID: route.current.terminalID) == nil)
            #expect(await f.local.surfaceSession(source.id)?.process.isLive != true)
            #expect(await f.local.surfaceSession(route.current.terminalID)?.process.isLive != true)
            // No active source alias survives completion, even for its exact operation.
            await #expect(throws: (any Error).self) { try await host.terminate(source.id) }
            #expect(try f.service.events().filter { $0 == "start" }.count == 1)
            #expect(try f.service.events().filter { $0.hasPrefix("tui-argv:") }.count == (target == .tui ? 2 : 1))
            #expect(try f.service.events().filter { $0.hasPrefix("interrupt:") }.isEmpty)
        }
    }

    @Test(arguments: [OpenCodeSurface.tui, .conversation])
    func managedReplacementQuitEndsExactAllocationAndReplay(target: OpenCodeSurface) async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", managed: true)
        try await withFixture(fixture) { f in
            let tui = try await createTUI(f)
            let source = target == .conversation ? tui : try await f.host.switchSurface(tui.id,
                to: .conversation, operationID: UUID(), draft: nil)
            let operationID = UUID()
            let replacement = try await f.host.switchSurface(source.id, to: target, operationID: operationID, draft: nil)
            let recordID = try #require(replacement.recordID), policy = try #require(f.host.policy)
            let directory = try #require(f.directoryFixture).store()
            #expect(try await directory.capacityCount() == 1)
            try await f.host.terminateForQuit([replacement.id])
            #expect(try await policy.attemptState(recordID: recordID, terminalID: replacement.id)?.operationID == operationID)
            #expect(try await policy.attemptState(recordID: recordID, terminalID: replacement.id)?.outcome == .ended)
            #expect(try await directory.readAttemptEndIntent(terminalID: replacement.id) == nil)
            #expect(try await directory.capacityCount() == 0)
            // Replaying the exact positive observation is harmless; a stale
            // source observation must never resolve another allocation.
            let ended = try #require(try f.store.record(terminalID: replacement.id))
            await f.host.endManagedAttempt(replacement.id, current: ended.terminal)
            await f.host.endManagedAttempt(source.id, current: source)
            #expect(try await directory.capacityCount() == 0)
            if target == .tui {
                #expect(try #require(f.directoryFixture).scalarSQL("""
                    SELECT count(*) FROM ordinary_end_facts
                    WHERE operation_id = '\(operationID.uuidString)'
                      AND record_id = '\(recordID.rawValue.uuidString)'
                      AND terminal_id = '\(replacement.id.rawValue.uuidString)'
                    """) == 1)
                #expect(try f.store.operation(id: operationID) == nil)
            }
        }
    }

    @Test(arguments: ["local-reserved", "local-prepared", "local-aborted", "local-missing",
        "directory-reserved", "directory-prepared", "directory-committed", "directory-aborted", "directory-missing",
        "unknown", "record", "build", "host", "generation", "route-revision", "prepared"])
    func managedReplacementEndRetainsChargeWithoutExactPublishedBinding(boundary: String) async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", managed: true)
        try await withFixture(fixture) { f in
            let tui = try await createTUI(f)
            let conversation = try await f.host.switchSurface(tui.id, to: .conversation, operationID: UUID(), draft: nil)
            let operationID = UUID()
            let replacement = try await f.host.switchSurface(conversation.id, to: .tui, operationID: operationID, draft: nil)
            let recordID = try #require(replacement.recordID), policy = try #require(f.host.policy)
            let directory = try #require(f.directoryFixture).store()
            let state = try #require(await policy.surfaceReplacement(operationID))
            let route = state.request.replacementRoute
            try await policy.recordAttemptEndIntent(recordID: recordID, terminalID: replacement.id, host: route.current.host)
            let intent = try #require(await directory.readAttemptEndIntent(terminalID: replacement.id))
            let requestBytes = try JSONEncoder().encode(state.request)
            let preparedBytes = try JSONEncoder().encode(try #require(state.prepared))
            let otherID = UUID().uuidString
            if boundary.hasPrefix("local-") {
                let value = String(boundary.dropFirst(6))
                if value == "missing" {
                    try f.store.execute("UPDATE surface_replacement_attempts SET operation_id = ? WHERE operation_id = ?",
                        [.text(otherID), .text(operationID.uuidString)])
                } else {
                    try f.store.execute("UPDATE surface_replacement_attempts SET phase = ? WHERE operation_id = ?",
                        [.text(value), .text(operationID.uuidString)])
                }
            } else if boundary.hasPrefix("directory-") {
                let value = String(boundary.dropFirst(10))
                if value == "missing" {
                    try await directory.execute("UPDATE surface_replacements SET operation_id = ? WHERE operation_id = ?",
                        [.text(otherID), .text(operationID.uuidString)])
                } else {
                    try await directory.execute("UPDATE surface_replacements SET phase = ? WHERE operation_id = ?",
                        [.text(value), .text(operationID.uuidString)])
                }
            } else if boundary == "unknown" {
                try await directory.execute("UPDATE operations SET state = 'unknown' WHERE id = ?", [.text(operationID.uuidString)])
            } else if boundary == "route-revision" {
                try await directory.execute("UPDATE routes SET revision = revision + 1 WHERE record_id = ?",
                    [.text(recordID.rawValue.uuidString)])
            } else if boundary == "prepared" {
                try await directory.execute("UPDATE surface_replacements SET prepared = NULL WHERE operation_id = ?",
                    [.text(operationID.uuidString)])
            } else {
                let old: String
                switch boundary {
                case "record": old = recordID.rawValue.uuidString
                case "build": old = policy.build.rawValue
                case "host": old = route.current.host.hostID.uuidString
                default: old = route.current.host.generation.uuidString
                }
                let changed = Data(String(decoding: requestBytes, as: UTF8.self)
                    .replacingOccurrences(of: old, with: boundary == "build" ? String(repeating: "a", count: old.count) : otherID).utf8)
                try f.store.execute("UPDATE surface_replacement_attempts SET request = ? WHERE operation_id = ?",
                    [.data(changed), .text(operationID.uuidString)])
                try await directory.execute("UPDATE surface_replacements SET request = ? WHERE operation_id = ?",
                    [.data(changed), .text(operationID.uuidString)])
            }
            // Exercise a real owner-observed PTY end while the binding is
            // unavailable; neither a projection nor cleanup alone releases it.
            try await f.local.terminate(replacement.id)
            try await eventually {
                await f.local.sourceEndLiveStateIfPresent(replacement.id)?.processEndObserved == true
            }
            try f.store.recordObservedProcessEnd(recordID: recordID, terminalID: replacement.id, host: route.current.host)
            let ended = try #require(try f.store.record(terminalID: replacement.id))
            #expect(try f.store.hasObservedProcessEnd(recordID: recordID, terminalID: replacement.id, host: route.current.host))
            try f.store.recordAttemptCleanup(recordID: recordID, terminalID: replacement.id,
                host: route.current.host, state: .confirmed)
            await f.host.endManagedAttempt(replacement.id, current: ended.terminal)
            #expect(try await directory.capacityCount() == 1)
            #expect(try await directory.readAttemptEndIntent(terminalID: replacement.id) == intent)
            // Restore only the synthetic corruption, then replay the same proof.
            try f.store.execute("UPDATE surface_replacement_attempts SET operation_id = ?, phase = 'published', request = ? WHERE replacement_terminal = ?",
                [.text(operationID.uuidString), .data(requestBytes), .text(replacement.id.rawValue.uuidString)])
            try await directory.execute("UPDATE surface_replacements SET operation_id = ?, phase = 'completed', request = ?, prepared = ? WHERE operation_id IN (?, ?)",
                [.text(operationID.uuidString), .data(requestBytes), .data(preparedBytes), .text(operationID.uuidString), .text(otherID)])
            try await directory.execute("UPDATE operations SET state = 'live' WHERE id = ?", [.text(operationID.uuidString)])
            if boundary == "route-revision" {
                try await directory.execute("UPDATE routes SET revision = ? WHERE record_id = ?",
                    [.integer(Int64(route.revision)), .text(recordID.rawValue.uuidString)])
            }
            await f.host.endManagedAttempt(replacement.id, current: ended.terminal)
            #expect(try await directory.capacityCount() == 0)
            #expect(try await directory.readAttemptEndIntent(terminalID: replacement.id) == nil)
        }
    }

    @Test func managedPostcommitEndRetainsFailedSourceCleanup() async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", managed: true)
        try await withFixture(fixture) { f in
            let source = try await createTUI(f)
            let recordID = try #require(source.recordID), operationID = UUID()
            let policy = try #require(f.host.policy), host = f.host, store = f.store
            let gate = ReviewGate()
            await host.setManagedSurfacePublicationBarrierForTesting { replacementID in
                if try store.record(id: recordID)?.terminal.id == replacementID { await gate.pauseOnce() }
            }
            let switching = Task {
                do { return try await host.switchSurface(source.id, to: .conversation, operationID: operationID, draft: nil) }
                catch { await gate.skip(); throw error }
            }
            await gate.waitForArrival()
            do {
                try store.recordAttemptCleanup(recordID: recordID, terminalID: source.id,
                    host: policy.reference, state: .unconfirmed)
            } catch { await gate.release(); _ = await switching.result; throw error }
            let ending = Task { try await host.terminate(source.id) }
            do { try await eventually { await host.endingRecords.contains(recordID) } }
            catch { await gate.release(); _ = await switching.result; _ = await ending.result; throw error }
            await gate.release()
            switch await ending.result {
            case .success: Issue.record("End must join and report failed source cleanup")
            case .failure(let error): #expect(error as? HostLifecycleIssue == .sourceEndUnconfirmed)
            }
            if case .success = await switching.result { Issue.record("Unconfirmed cleanup must not complete the switch") }
            let state = try #require(await policy.surfaceReplacement(operationID))
            #expect(state.phase == .committed)
            #expect(state.cleanup == nil)
            #expect(try await policy.route(recordID: recordID) == state.request.replacementRoute)
            #expect(try await policy.attemptState(recordID: recordID, terminalID: source.id)?.outcome != .ended)
            #expect(try store.attemptCleanup(recordID: recordID, terminalID: source.id,
                host: policy.reference) == .unconfirmed)
            let directory = try #require(f.directoryFixture).store()
            #expect(try await directory.capacityCount() == 2)
            await #expect(throws: HostLifecycleIssue.sourceEndUnconfirmed) {
                _ = try await host.switchSurface(source.id, to: .conversation, operationID: operationID, draft: nil)
            }
            #expect(try await directory.capacityCount() == 2)
            #expect(try await policy.surfaceReplacement(operationID)?.phase == .committed)
            #expect(try f.service.events().filter { $0 == "start" }.count == 1)
            #expect(try f.service.events().filter { $0.hasPrefix("tui-argv:") }.count == 1)
            #expect(await f.local.retirementObstruction() != nil)
        }
    }

    @Test func catalogueRepairPreservesLiveReplacementWhileSourceCleanupIsUnconfirmed() async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", managed: true)
        try await withFixture(fixture) { f in
            let source = try await createTUI(f)
            let recordID = try #require(source.recordID), operationID = UUID()
            let host = f.host, store = f.store, policy = try #require(f.host.policy)
            let directory = try #require(f.directoryFixture).store()
            await host.setManagedSurfacePublicationBarrierForTesting { replacementID in
                if try store.record(id: recordID)?.terminal.id == replacementID {
                    try store.recordAttemptCleanup(recordID: recordID, terminalID: source.id,
                        host: policy.reference, state: .unconfirmed)
                }
            }
            await #expect(throws: HostLifecycleIssue.sourceEndUnconfirmed) {
                _ = try await host.switchSurface(source.id, to: .conversation, operationID: operationID, draft: nil)
            }
            let state = try #require(await policy.surfaceReplacement(operationID))
            let replacementID = state.request.replacementID
            #expect(state.phase == .committed)
            #expect(try store.surfaceReplacementAttempt(operationID)?.phase == .published)

            // Hold unrelated Local publications while checking the catalogue's own stream.
            let localPublication = ReviewGate()
            await host.setManagedPublicationBarrierForTesting { await localPublication.pauseOnce() }
            await f.local.flushSessionPublicationsForTesting()
            await localPublication.waitForArrival()
            do {
                let before = try #require(try store.record(id: recordID))
                #expect(before.terminal.id == replacementID && before.terminal.process == .running)
                let events = try f.service.events()
                for _ in 0..<2 {
                    let repairGate = ReviewGate()
                    await host.setManagedSurfacePublicationBarrierForTesting { _ in await repairGate.pauseOnce() }
                    // Subscribing performs a normal catalogue read and schedules repair.
                    let updates = await host.sessionUpdates()
                    var iterator = updates.makeAsyncIterator()
                    #expect(await iterator.next()?.first { $0.id == replacementID }?.process == .running)
                    await repairGate.waitForArrival()
                    let repair = await host.surfaceReconciliationTask
                    #expect(repair != nil)
                    #expect(try store.record(id: recordID) == before)
                    #expect(await host.sessions().first { $0.id == replacementID }?.process == .running)
                    await repairGate.release()
                    await repair?.value
                    #expect(try store.record(id: recordID) == before)
                    let unchangedUpdate = await withTaskGroup(of: Bool.self) { group in
                        group.addTask {
                            var next = updates.makeAsyncIterator()
                            return await next.next() != nil
                        }
                        group.addTask { try? await Task.sleep(for: .milliseconds(100)); return false }
                        let published = await group.next() ?? false
                        group.cancelAll()
                        return published
                    }
                    #expect(!unchangedUpdate)
                }
                #expect(try await policy.surfaceReplacement(operationID) == state)
                #expect(try await policy.route(recordID: recordID) == state.request.replacementRoute)
                #expect(try await directory.capacityCount() == 2)
                #expect(try store.attemptCleanup(recordID: recordID, terminalID: source.id,
                    host: policy.reference) == .unconfirmed)
                #expect(try f.service.events() == events)
                #expect(await f.local.surfaceSession(source.id)?.process.isLive == true)
            } catch {
                await localPublication.release()
                throw error
            }
            await localPublication.release()
        }
    }

    @Test func publishedRepairStaysRetryableAfterTransientDirectoryReadFailure() async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", managed: true)
        try await withFixture(fixture) { f in
            let source = try await createTUI(f)
            let recordID = try #require(source.recordID)
            let policy = try #require(f.host.policy)
            let directoryFixture = try #require(f.directoryFixture)
            let directory = try directoryFixture.store()
            let host = f.host, operationID = UUID()

            // Publish the replacement, then fail before live authority. The local
            // journal is `.published`, the directory route is committed and the
            // source has not been released.
            let initialFault = SequentialBarrier(failOn: 2)
            await host.setManagedSurfacePublicationBarrierForTesting { _ in
                try await initialFault.invoke()
            }
            await #expect(throws: (any Error).self) {
                _ = try await host.switchSurface(source.id, to: .conversation,
                    operationID: operationID, draft: nil)
            }
            let published = try #require(try f.store.surfaceReplacementAttempt(operationID))
            #expect(published.phase == .published)
            #expect(try await policy.surfaceReplacement(operationID)?.phase == .committed)

            // Let the catalogue repair reach its committed live-authority read,
            // then make both exact directory reads fail transiently. Cleanup's
            // attempt read fails first; the post-repair catalogue read is the one
            // that must not retire the operation.
            let gate = ReviewGate()
            await host.setManagedSurfacePublicationBarrierForTesting { _ in await gate.pauseOnce() }
            _ = await host.sessions()
            await gate.waitForArrival()
            let repair = try #require(await host.surfaceReconciliationTask)
            do {
                try directoryFixture.executeSQL("ALTER TABLE surface_replacements RENAME TO held_replacements")
                try directoryFixture.executeSQL("ALTER TABLE operations RENAME TO held_operations")
            } catch {
                await gate.release()
                throw error
            }
            await gate.release()
            await repair.value
            // The transient failure proved nothing about the operation. Check the
            // in-memory retirement cache before restoring the schema, while no
            // background catalogue read can legitimately finish the repair.
            #expect(await host.completedPublishedSurfaceOperations.contains(operationID) == false)
            try directoryFixture.executeSQL("ALTER TABLE held_operations RENAME TO operations")
            try directoryFixture.executeSQL("ALTER TABLE held_replacements RENAME TO surface_replacements")
            await host.setManagedSurfacePublicationBarrierForTesting(nil)

            // The exact published journal stays retryable. A later catalogue read
            // completes it without acquiring another replacement.
            #expect(try await policy.surfaceReplacement(operationID)?.phase == .committed)
            #expect(try f.store.surfaceReplacementAttempt(operationID)?.phase == .published)
            try await eventually {
                _ = await host.sessions()
                return try await policy.surfaceReplacement(operationID)?.phase == .completed
            }
            let completed = try #require(await policy.surfaceReplacement(operationID))
            let route = try #require(await policy.route(recordID: recordID))
            #expect(route == completed.request.replacementRoute)
            #expect(try f.store.record(id: recordID)?.terminal.id == published.request.replacementID)
            #expect(try f.store.record(id: recordID)?.terminal.process.isLive == true)
            #expect(try f.store.pendingSurfaceReplacementCount() == 0)
            #expect(try await directory.capacityCount() == 1)
            #expect(try f.service.events().filter { $0 == "start" }.count == 1)
            #expect(try f.service.events().filter { $0.hasPrefix("tui-argv:") }.count == 1)
            #expect(try !f.service.events().contains { $0.hasPrefix("tui-input:") })
            #expect(await f.local.surfaceSession(source.id)?.process.isLive != true)
        }
    }

    @Test func managedEndCancelsOnlyItsProvisionalSwitchAndKeepsPositiveConversationProof() async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", tuiReportDelay: 1, managed: true)
        try await withFixture(fixture) { f in
            let tui = try await createTUI(f)
            let source = try await f.host.switchSurface(tui.id, to: .conversation, operationID: UUID(), draft: nil)
            let recordID = try #require(source.recordID)
            let policy = try #require(f.host.policy)
            let operationID = UUID()
            let host = f.host
            let switching = Task { try await host.switchSurface(source.id, to: .tui,
                operationID: operationID, draft: "retained draft") }
            try await eventually { try f.service.events().filter { $0.hasPrefix("tui-argv:") }.count == 2 }
            try await f.host.terminate(source.id)
            _ = await switching.result
            let state = try #require(await policy.surfaceReplacement(operationID))
            #expect(state.phase == .aborted)
            let route = try #require(await policy.route(recordID: recordID))
            #expect(route.current.terminalID == source.id)
            #expect(try f.store.recordForRoute(route).terminal.process.isLive == false)
            #expect(try !f.store.hasObservedProcessEnd(recordID: recordID, terminalID: source.id, host: route.current.host))
            #expect(try await policy.attemptState(recordID: recordID, terminalID: source.id)?.outcome == .ended)
            // The fixture has no active execution; cleanup must not invent one.
            #expect(try f.service.events().filter { $0.hasPrefix("interrupt:") }.isEmpty)
        }
    }

    @Test func ordinaryConversationEndCannotBeRelabeledAsUpgradeStop() async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", managed: true)
        try await withFixture(fixture) { f in
            let tui = try await createTUI(f)
            let source = try await f.host.switchSurface(tui.id, to: .conversation, operationID: UUID(), draft: nil)
            let recordID = try #require(source.recordID)
            let policy = try #require(f.host.policy)
            let route = try #require(await policy.route(recordID: recordID))
            try await f.host.terminate(source.id)
            let stop = try #require(try f.store.confirmedConversationEnd(recordID: recordID, terminal: route.current))
            let context = try await f.host.reviewForUpgrade(recordID: recordID, restoration: nil)
            let directoryFixture = try #require(f.directoryFixture)
            let directory = try directoryFixture.store()
            let target = directoryFixture.runtime(key: try directoryFixture.key())
            try await directory.register(target)
            try await directory.activate(target.key, order: directoryFixture.order(build: 2),
                expectedRevision: try await directory.snapshot().revision, explicit: true)
            let plan = HostUpgradePlan(id: UUID(), route: route, target: target.key, context: context)
            try await directory.reserveUpgrade(plan)
            try await directory.advance(HostUpgradeStatus(id: plan.id, phase: .endingSource,
                source: route.current, target: nil, issue: nil), expected: .prepared)
            _ = try await directory.admitSourceEnd(plan)
            // The historical ordinary stop is exact end proof for the already
            // ended attempt. It is reused as-is: no upgrade-purpose relabeling,
            // no second client stop and no fabricated PTY observation.
            let receipt = try await f.host.endForUpgrade(plan)
            #expect(receipt.conversationStop == stop)
            #expect(receipt.sourceSurface == OpenCodeSurface.conversation)
            #expect(receipt.context == context)
            #expect(try f.store.confirmedConversationEnd(recordID: recordID, terminal: route.current) == stop)
            #expect(try f.store.conversationStopIntent(allocationID: stop.identity.allocationID,
                operationID: plan.id, purpose: .upgrade) == nil)
            #expect(try f.store.isAttemptTransferred(terminalID: source.id))
            #expect(try !f.store.hasObservedProcessEnd(
                recordID: recordID, terminalID: source.id, host: route.current.host))
            #expect(try await policy.sourceEnd(id: plan.id) == receipt)
            #expect(try await directory.route(recordID) == route)
        }
    }

    @Test func managedConversationMaintenanceStopsRealClientAndNeverWritesPTYProof() async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", managed: true)
        try await withFixture(fixture) { f in
            let tui = try await createTUI(f)
            let source = try await f.host.switchSurface(tui.id, to: .conversation, operationID: UUID(), draft: nil)
            let directoryFixture = try #require(f.directoryFixture)
            let directory = try directoryFixture.store()
            let target = directoryFixture.runtime(key: try directoryFixture.key())
            try await directory.register(target)
            let targetHost = HostReference(hostID: target.hostID, generation: UUID())
            try await directory.publishExecutingGeneration(targetHost, build: target.key)
            let publication = try HostMaintenancePublicationIdentity(build: target.key, namespace: target.namespace,
                bundleRelativePath: target.bundleRelativePath,
                entries: [.init(path: "", device: 1, inode: 2, linkCount: 1, mode: 0o40700, size: 0,
                    modifiedSeconds: 1, modifiedNanoseconds: 0)])
            let review = try await directory.reviewMaintenance(target: target.key, targetHost: targetHost,
                publication: publication)
            let driver = UUID()
            _ = try await directory.claimMaintenance(review, driverID: driver)
            let attempt = try #require(review.attempts.first { $0.route.current.terminalID == source.id })
            let request = HostMaintenanceEndRequest(identity: HostMaintenanceEffectIdentity(reviewID: review.id,
                effectID: try #require(attempt.effectID), recordID: attempt.route.recordID,
                terminal: attempt.route.current), driverID: driver)
            let status = try await f.host.endForMaintenance(request)
            #expect(status.hasConfirmedOwnedExecution)
            #expect(status.pty == .unconfirmed)
            let stop = try #require(status.conversation?.stop)
            #expect(stop.identity.purpose == .maintenance)
            #expect(stop.identity.operationID == request.identity.effectID)
            #expect(try !f.store.hasObservedProcessEnd(recordID: request.identity.recordID,
                terminalID: source.id, host: request.identity.terminal.host))
            #expect(try await f.host.endForMaintenance(request) == status)
            #expect(await f.local.surfaceSession(source.id)?.process.isLive == false)
            try await directory.activateMaintenanceTarget(review.id, driverID: driver)
            #expect(try await directory.snapshot().active == target.key)
        }
    }

    private func eventually(timeout: Duration = .seconds(8),
                            _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while true {
            if try await condition() { return }
            guard ContinuousClock.now < deadline else { throw FixtureFailure.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func seedConversation(_ fixture: SwitchFixture, tabs: [String],
                                  selected: String,
                                  operationID: UUID = UUID()) async throws -> TerminalSession {
        let tabIDs = tabs.map(HarnessSessionID.init)
        let selectedID = HarnessSessionID(selected)
        let recordID = SessionRecordID()
        var launch = OpenCodeLaunchContext(workingDirectory: fixture.service.root.path,
                                           home: fixture.environment["HOME"] ?? fixture.service.root.path)
        launch.profile = .v2_1_4
        launch.reportedVersion = "2.2.5"
        if let database = fixture.environment["OPENCODE_DB"] { launch.databaseOverride = database }
        let resume = OpenCodeResumeContext(sessionID: selectedID, launch: launch,
                                           evidence: .explicitSelection)
        var terminal = TerminalSession(
            title: "OpenCode", workingDirectory: fixture.service.root.path, harness: .opencode,
            process: .exited(code: nil), openCodeResume: resume, surface: .conversation,
            openCodeConversationTabs: tabIDs, openCodeConversationSelected: selectedID
        )
        terminal.recordID = recordID
        try fixture.store.save(RetainedSession(id: recordID, generation: fixture.host.generation,
                                               terminal: terminal, revision: 0))
        let recovered = try await fixture.host.recover(
            terminal.id, configuration: nil, operationID: operationID
        )
        try await eventually {
            await fixture.host.sessions().first(where: { $0.id == recovered.id })?
                .openCodeConversationTabs == tabIDs
        }
        return await fixture.host.sessions().first(where: { $0.id == recovered.id }) ?? recovered
    }

    private func createTUIStarted(_ fixture: SwitchFixture) async throws -> TerminalSession {
        var spec = TerminalLaunchSpec(
            executable: "/bin/sh", arguments: ["-li"],
            workingDirectory: fixture.service.root.path, title: "OpenCode",
            harness: .opencode, startup: HarnessStartup(harness: .opencode)
        )
        spec.directHarnessStartup = true
        spec.shellIntegrationEnabled = false
        let created = try await fixture.host.create(spec)
        try await eventually(timeout: .seconds(10)) {
            try fixture.service.events().contains { $0.hasPrefix("tui-argv:") }
        }
        return created
    }

    private func createTUI(_ fixture: SwitchFixture,
                           configuration: OpenCodeConfigurationReference? = nil,
                           resume: HarnessSessionID? = nil) async throws -> TerminalSession {
        var spec = TerminalLaunchSpec(
            executable: "/bin/sh", arguments: ["-li"],
            workingDirectory: fixture.service.root.path, title: "OpenCode",
            harness: .opencode, startup: HarnessStartup(harness: .opencode, resumeSessionID: resume),
            openCodeConfiguration: configuration
        )
        spec.directHarnessStartup = true
        spec.shellIntegrationEnabled = false
        let created = try await fixture.host.create(spec)
        try await eventually(timeout: .seconds(15)) {
            guard let current = await fixture.host.sessions().first(where: { $0.id == created.id }),
                  current.openCodeNativeTabs?.snapshot.complete == true,
                  current.openCodeResume != nil else { return false }
            return true
        }
        return await fixture.host.sessions().first(where: { $0.id == created.id }) ?? created
    }

    private func session(_ fixture: SwitchFixture, _ id: TerminalSessionID) async -> TerminalSession? {
        await fixture.host.sessions().first(where: { $0.id == id })
    }

    private func tuiArguments(_ fixture: SwitchFixture) throws -> [[String]] {
        try fixture.service.events()
            .filter { $0.hasPrefix("tui-argv:") }
            .map { try JSONDecoder().decode([String].self, from: Data($0.dropFirst("tui-argv:".count).utf8)) }
    }

    private func tuiPIDs(_ fixture: SwitchFixture) throws -> [Int32] {
        try fixture.service.events().filter { $0.hasPrefix("tui-pid:") }.compactMap { line in
            Int32(line.dropFirst("tui-pid:".count).split(separator: "|").first ?? "")
        }
    }

    private func pasteBytes(_ fixture: SwitchFixture) throws -> [UInt8] {
        let hex = try fixture.service.events()
            .filter { $0.hasPrefix("tui-input:") }
            .map { String($0.dropFirst("tui-input:".count)) }
            .joined()
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let end = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<end], radix: 16) else { throw FixtureFailure.unavailable }
            bytes.append(byte); index = end
        }
        return bytes
    }

    private func waitUntilDead(_ pid: Int32, timeout: Duration = .seconds(8)) async throws {
        let deadline = ContinuousClock.now + timeout
        while kill(pid, 0) == 0 {
            guard ContinuousClock.now < deadline else { throw FixtureFailure.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitForActivity(_ fixture: SwitchFixture, _ id: TerminalSessionID,
                                 agent: AgentStatus? = nil) async throws {
        try await eventually(timeout: .seconds(15)) {
            guard let value = await fixture.host.sessions().first(where: { $0.id == id }),
                  value.activity?.status.monitoring == .live else { return false }
            return agent.map { value.activity?.status.agent == $0 } ?? true
        }
    }

    // MARK: - Successful switching

    @Test func guiToTuiOnSameGeneration() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a",
            activeSession: "ses-a", rpc: true
        )
        try await withFixture(fixture) { f in
            let remote = try #require(f.remote)
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            let attachment = try await remote.attachConversation(source.id)
            let switched = try await remote.switchSurface(
                source.id, to: .tui, operationID: UUID(), draft: nil
            )
            #expect(switched.id != source.id)
            #expect(switched.recordID == source.recordID)
            #expect(switched.surface == nil)
            #expect(try f.service.events().filter { $0 == "start" }.count == 1)
            let args = try #require(try tuiArguments(f).first)
            #expect(args.first == "--server")
            #expect(args.contains("-s"))
            #expect(args.contains("ses-a"))
            withExtendedLifetime(attachment) {}
            try await eventually {
                guard let current = await f.host.sessions().first(where: { $0.id == switched.id }) else { return false }
                return current.openCodeNativeTabs?.snapshot.complete == true
            }
        }
    }

    @Test func tuiToGuiOnSameGeneration() async throws {
        let fixture = try await Self.make(
            history: ["ses-a", "ses-b"], tuiTabs: ["ses-a", "ses-b"], tuiSelected: "ses-a",
            activeSession: "ses-a", rpc: true
        )
        try await withFixture(fixture) { f in
            let remote = try #require(f.remote)
            let source = try await createTUI(f)
            let attachment = try await remote.attach(source.id)
            let switched = try await remote.switchSurface(
                source.id, to: .conversation, operationID: UUID(), draft: nil
            )
            #expect(switched.id != source.id)
            #expect(switched.recordID == source.recordID)
            #expect(switched.surface == .conversation)
            #expect(switched.openCodeConversationTabs == ["ses-a", "ses-b"].map(HarnessSessionID.init))
            #expect(switched.openCodeConversationSelected == HarnessSessionID("ses-a"))
            #expect(try f.service.events().filter { $0 == "start" }.count == 1)
            withExtendedLifetime(attachment) {}
            try await waitForActivity(f, switched.id, agent: .working)
        }
    }

    @Test func noPathCallsInterrupt() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a", activeSession: "ses-a"
        )
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            try await waitForActivity(f, source.id, agent: .working)
            let tui = try await f.host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
            let gui = try await f.host.switchSurface(tui.id, to: .conversation, operationID: UUID(), draft: nil)
            try await waitForActivity(f, gui.id, agent: .working)
            #expect(try !f.service.events().contains { $0.hasPrefix("interrupt:") })
            #expect(try f.service.events().filter { $0 == "start" }.count == 1)
        }
    }

    @Test func retiredTuiExitLeavesLeaseFree() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a", activeSession: "ses-a"
        )
        try await withFixture(fixture) { f in
            let source = try await createTUI(f)
            let gui = try await f.host.switchSurface(source.id, to: .conversation, operationID: UUID(), draft: nil)
            try await eventually(timeout: .seconds(8)) {
                try f.service.events().contains("tui-exit")
            }
            let pid = try #require(try tuiPIDs(f).first)
            try await waitUntilDead(pid)
            // The retired TUI lease released before exit, so the GUI's lease alone keeps
            // the core alive and a later End is the first event that drains it.
            #expect(try !f.service.events().contains("eof"))
            #expect(try !f.service.events().contains { $0.hasPrefix("interrupt:") })
            try await f.host.terminateForQuit([gui.id])
            try await eventually(timeout: .seconds(8)) { try f.service.events().contains("eof") }
        }
    }

    @Test func recordIDIsStableAndTerminalIDChanges() async throws {
        let fixture = try await Self.make(history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a")
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            let recordID = try #require(source.recordID)
            let switched = try await f.host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
            #expect(switched.recordID == recordID)
            #expect(switched.id != source.id)
            #expect(try f.store.record(terminalID: source.id) == nil)
            let saved = try #require(try f.store.record(id: recordID))
            #expect(saved.terminal.id == switched.id)
            #expect(try f.store.count() == 1)
        }
    }

    @Test func routeFollowsThroughRecordID() async throws {
        let fixture = try await Self.make(history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a")
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            let recordID = try #require(source.recordID)
            let switched = try await f.host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
            let routed = try #require(try f.store.record(id: recordID))
            #expect(routed.terminal.id == switched.id)
            #expect(try f.store.record(terminalID: source.id) == nil)
            #expect(await f.host.sessions().filter { $0.recordID == recordID }.map(\.id) == [switched.id])
        }
    }

    @Test func remainingTabsOpenedThenOriginalSelected() async throws {
        let fixture = try await Self.make(
            history: ["ses-a", "ses-b", "ses-c"], tuiTabs: ["ses-b"], tuiSelected: "ses-b",
            activeSession: "ses-b"
        )
        try await withFixture(fixture) { f in
            let source = try await seedConversation(
                f, tabs: ["ses-a", "ses-b", "ses-c"], selected: "ses-b"
            )
            let switched = try await f.host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
            try await eventually {
                guard let current = await f.host.sessions().first(where: { $0.id == switched.id }),
                      let tabs = current.openCodeNativeTabs else { return false }
                return Set(tabs.snapshot.tabs.map(\.sessionID)) == Set(["ses-a", "ses-b", "ses-c"].map(HarnessSessionID.init))
                    && tabs.snapshot.route == .session(HarnessSessionID("ses-b"))
            }
            let commands = try f.service.events().filter { $0.hasPrefix("tui-tab:") }
            #expect(commands.contains("tui-tab:open:ses-a"))
            #expect(commands.contains("tui-tab:open:ses-c"))
            let select = try #require(commands.lastIndex(of: "tui-tab:select:ses-b"))
            let finalOpen = commands.indices.filter { commands[$0].hasPrefix("tui-tab:open:") }.max()
            #expect(finalOpen.map { $0 < select } == true)
        }
    }

    @Test func draftPastedBracketedAndNeverInArgv() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a", activeSession: "ses-a"
        )
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            let draft = "hello\nworld\u{1B}[201~evil"
            _ = try await f.host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: draft)
            try await eventually { try !self.pasteBytes(f).isEmpty }
            let bytes = try pasteBytes(f)
            let prefix = Array("\u{1B}[200~".utf8)
            let suffix = Array("\u{1B}[201~".utf8)
            #expect(bytes.starts(with: prefix))
            #expect(bytes.suffix(suffix.count) == suffix[...])
            #expect(bytes == prefix + Array("hello\nworld[201~evil".utf8) + suffix)
            let arguments = try tuiArguments(f)
            #expect(arguments.allSatisfy { !$0.contains { $0.contains("hello") || $0.contains("evil") } })
        }
    }

    @Test func emptyDraftPastesNothing() async throws {
        let fixture = try await Self.make(history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a")
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            _ = try await f.host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: "")
            #expect(try !f.service.events().contains { $0.hasPrefix("tui-input:") })
        }
    }

    @Test func tabsSeededFromLastBridgeSnapshot() async throws {
        let fixture = try await Self.make(
            history: ["ses-a", "ses-b", "ses-c"], tuiTabs: ["ses-a", "ses-b", "ses-c"],
            tuiSelected: "ses-b", activeSession: "ses-b"
        )
        try await withFixture(fixture) { f in
            let source = try await createTUI(f)
            let switched = try await f.host.switchSurface(
                source.id, to: .conversation, operationID: UUID(), draft: nil
            )
            #expect(switched.openCodeConversationTabs == ["ses-a", "ses-b", "ses-c"].map(HarnessSessionID.init))
            #expect(switched.openCodeConversationSelected == HarnessSessionID("ses-b"))
            #expect(switched.openCodeResume?.sessionID == HarnessSessionID("ses-b"))
        }
    }

    // MARK: - Failure boundaries

    /// R1: a failed tab open must not be swallowed, even when the selected tab has no
    /// result. The record must still name the original conversation surface and its
    /// lease/process, while the owned provisional TUI is cleaned up.
    @Test func failedTabRestoreKeepsOriginalSurfaceWithoutSelectedResult() async throws {
        let fixture = try await Self.make(
            history: ["ses-a", "ses-b"], tuiTabs: ["ses-b"], tuiSelected: "ses-b",
            activeSession: "ses-b", controlRejectKinds: ["open"]
        )
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a", "ses-b"], selected: "ses-a")
            let recordID = try #require(source.recordID)
            do {
                _ = try await f.host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
                Issue.record("A replacement without the intended tabs was committed")
            } catch {
                #expect(error is TerminalHostError)
            }
            #expect(try f.store.record(id: recordID)?.terminal.id == source.id)
            #expect(await session(f, source.id)?.surface == .conversation)
            #expect(await session(f, source.id)?.process.isLive == true)
            #expect(try !f.service.events().contains { $0.hasPrefix("interrupt:") })
            #expect(try f.store.count() == 1)
            // The owned replacement TUI was discarded, never leaked or reused.
            try await eventually(timeout: .seconds(10)) {
                try f.service.events().contains("tui-exit")
            }
            let pid = try #require(try tuiPIDs(f).first)
            try await waitUntilDead(pid)
            // The source surface remains the record's only lifetime; nothing was
            // committed on the failed path, so no second TUI process is left behind.
            #expect(try f.service.events().filter { $0.hasPrefix("tui-argv:") }.count == 1)
            #expect(try f.store.record(id: recordID)?.terminal.id == source.id)
        }
    }

    @Test func bridgeTimeoutKeepsGuiAndKillsNewTui() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a", tuiReportDelay: 20
        )
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            do {
                _ = try await f.host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
                Issue.record("A missing bridge report did not time out")
            } catch {
                #expect(error is TerminalHostError)
            }
            #expect(await session(f, source.id)?.surface == .conversation)
            #expect(try f.store.count() == 1)
            #expect(try !f.service.events().contains { $0.hasPrefix("interrupt:") })
            try await eventually(timeout: .seconds(10)) {
                try f.service.events().contains("tui-exit")
            }
            let pid = try #require(try tuiPIDs(f).first)
            try await waitUntilDead(pid)
        }
    }

    @Test func spawnFailureKeepsGui() async throws {
        let fixture = try await Self.make(history: ["ses-a"], hookValid: false)
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            await #expect(throws: (any Error).self) {
                _ = try await f.host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
            }
            #expect(await session(f, source.id)?.surface == .conversation)
            #expect(try !f.service.events().contains { $0.hasPrefix("tui-argv:") })
            #expect(try f.store.count() == 1)
        }
    }

    @Test func conversationStartFailureKeepsTui() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a"
        )
        try await withFixture(fixture) { f in
            let configuration = f.service.root.appendingPathComponent("selected-opencode.json")
            try Data("{}".utf8).write(to: configuration)
            let reference = OpenCodeConfigurationReference(name: "fixture", path: configuration.path)
            let source = try await createTUI(f, configuration: reference)
            try FileManager.default.removeItem(at: configuration)
            await #expect(throws: (any Error).self) {
                _ = try await f.host.switchSurface(
                    source.id, to: .conversation, operationID: UUID(), draft: nil
                )
            }
            #expect(await session(f, source.id)?.surface == nil)
            #expect(await session(f, source.id)?.process.isLive == true)
            #expect(try !f.service.events().contains { $0.hasPrefix("interrupt:") })
            #expect(try f.store.count() == 1)
        }
    }

    @Test func versionMismatchKeepsGuiWithReason() async throws {
        let fixture = try await Self.make(history: ["ses-a"], tuiReport: true, tuiTabs: ["ses-a"], tuiSelected: "ses-a")
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            let replacement = """
            #!/bin/sh
            if [ "$1" = "--version" ]; then echo 2.1.4; exit 0; fi
            echo 2.1.4; exit 7
            """
            try Data(replacement.utf8).write(to: f.service.executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.service.executable.path)
            do {
                _ = try await f.host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
                Issue.record("A mismatched runtime was accepted")
            } catch let error as TerminalHostError {
                guard case .launchFailed(let reason) = error else {
                    Issue.record("The mismatch did not carry a launch reason: \(error)"); return
                }
                #expect(!reason.isEmpty)
            }
            #expect(await session(f, source.id)?.surface == .conversation)
            #expect(try !f.service.events().contains { $0.hasPrefix("tui-argv:") })
            #expect(try f.service.events().filter { $0 == "start" }.count == 1)
        }
    }

    @Test func concurrentSwitchRefused() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a", tuiReportDelay: 0.6
        )
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            let host = f.host
            let first = Task { try await host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil) }
            try await eventually { try f.service.events().contains { $0.hasPrefix("tui-argv:") } }
            do {
                _ = try await f.host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
                Issue.record("A concurrent switch was accepted")
            } catch {
                #expect(error as? TerminalHostError == .stillRunning)
            }
            _ = try await first.value
            #expect(try f.service.events().filter { $0.hasPrefix("tui-argv:") }.count == 1)
        }
    }

    @Test func duplicateOperationIDReturnsSameResult() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a", tuiReportDelay: 0.5
        )
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            let operationID = UUID()
            let host = f.host
            let first = Task {
                try await host.switchSurface(source.id, to: .tui, operationID: operationID, draft: nil)
            }
            try await eventually { try f.service.events().contains { $0.hasPrefix("tui-argv:") } }
            let duplicate = try await f.host.switchSurface(
                source.id, to: .tui, operationID: operationID, draft: nil
            )
            let original = try await first.value
            #expect(duplicate.id == original.id)
            #expect(duplicate.recordID == original.recordID)
            #expect(try f.service.events().filter { $0.hasPrefix("tui-argv:") }.count == 1)
        }
    }

    // MARK: - Lifecycle fences

    @Test func endDuringSwitchAbandonsAndInterrupts() async throws {
        let fixture = try await Self.make(
            history: ["ses-a", "ses-b"], tuiTabs: ["ses-a"], tuiSelected: "ses-a",
            activeSession: "ses-a", tuiReportDelay: 1.5
        )
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            let survivor = try await seedConversation(f, tabs: ["ses-b"], selected: "ses-b")
            let host = f.host
            let switching = Task {
                try await host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
            }
            try await eventually { try f.service.events().contains { $0.hasPrefix("tui-argv:") } }
            try await f.host.terminate(source.id)
            _ = await switching.result
            try await eventually {
                await self.session(f, source.id)?.process.isLive == false
            }
            #expect(await session(f, source.id)?.process.isLive == false)
            #expect(await session(f, survivor.id)?.process.isLive == true)
            #expect(try f.service.events().contains("interrupt:/api/session/ses-a/interrupt"))
            #expect(try !f.service.events().contains("interrupt:/api/session/ses-b/interrupt"))
            let pid = try #require(try tuiPIDs(f).first)
            try await waitUntilDead(pid)
            #expect(try f.store.count() == 2)
            #expect(try f.store.record(id: source.recordID ?? SessionRecordID())?.terminal.id == source.id)
        }
    }

    @Test func hostStopDuringSwitchLeavesNoOrphan() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a", tuiReportDelay: 20
        )
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            let host = f.host
            let switching = Task {
                try await host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
            }
            try await eventually { try f.service.events().contains { $0.hasPrefix("tui-argv:") } }
            let pid = try #require(try tuiPIDs(f).first)
            await f.host.shutdown()
            _ = await switching.result
            try await waitUntilDead(pid)
            #expect(try f.service.events().contains("tui-exit") || f.service.events().contains("tui-eof"))
            #expect(try !f.service.events().contains { $0.hasPrefix("interrupt:") })
            #expect(try f.store.count() == 1)
        }
    }

    @Test func statusStaysContinuousAcrossSwitch() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a", activeSession: "ses-a"
        )
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            try await waitForActivity(f, source.id, agent: .working)
            let switched = try await f.host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
            try await waitForActivity(f, switched.id, agent: .working)
            let current = try #require(await session(f, switched.id))
            #expect(current.activity?.status.agent == .working)
            #expect(current.activity?.status.monitoring == .live)
            #expect(current.activity?.ended == false)
            #expect(current.activity?.status.lastTurnResult == nil)
        }
    }

    // MARK: - Review fixes

    @Test(arguments: [false, true])
    func endKeepsRecordExcludedThroughoutLocalCleanup(batch: Bool) async throws {
        let fixture = try await Self.make(
            history: ["ses-a", "ses-b", "ses-c"], tuiTabs: ["ses-a"], tuiSelected: "ses-a",
            activeSession: "ses-a", interruptHold: true
        )
        try await withFixture(fixture) { f in
            defer { f.service.releaseInterrupt() }
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            let second = try await seedConversation(f, tabs: ["ses-b"], selected: "ses-b")
            let survivor = try await seedConversation(f, tabs: ["ses-c"], selected: "ses-c")
            try await waitForActivity(f, source.id, agent: .working)
            let host = f.host
            let ending = Task {
                if batch { try await host.terminateForQuit([source.id, second.id]) }
                else { try await host.terminate(source.id) }
            }
            try await eventually { try f.service.events().contains { $0.hasPrefix("interrupt-held:") } }
            do {
                _ = try await host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
                Issue.record("A switch was admitted while outer End was still cleaning up")
            } catch {
                #expect(error as? TerminalHostError == .stillRunning)
            }
            do {
                try await host.terminate(source.id)
                Issue.record("A duplicate End was admitted while the first End owned the record")
            } catch {
                #expect(error as? TerminalHostError == .stillRunning)
            }
            // The refused duplicate must leave the first End's exclusion intact.
            await #expect(throws: TerminalHostError.stillRunning) {
                _ = try await host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
            }
            f.service.releaseInterrupt()
            try await ending.value
            try await eventually { await self.session(f, source.id)?.process.isLive == false }
            #expect(await session(f, second.id)?.process.isLive == !batch)
            #expect(await session(f, survivor.id)?.process.isLive == true)
            #expect(try f.store.record(id: source.recordID ?? SessionRecordID())?.terminal.id == source.id)
        }
    }

    @Test func failedBatchResolutionReleasesOnlyItsOwnEndAdmissions() async throws {
        let fixture = try await Self.make(
            history: ["ses-a", "ses-c"], tuiTabs: ["ses-a"], tuiSelected: "ses-a",
            activeSession: "ses-c", interruptHold: true
        )
        try await withFixture(fixture) { f in
            defer { f.service.releaseInterrupt() }
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            let other = try await seedConversation(f, tabs: ["ses-c"], selected: "ses-c")
            try await waitForActivity(f, other.id, agent: .working)
            let host = f.host
            let endingOther = Task { try await host.terminate(other.id) }
            try await eventually { try f.service.events().contains { $0.hasPrefix("interrupt-held:") } }
            await #expect(throws: TerminalHostError.notRunning) {
                try await host.terminateForQuit([source.id, TerminalSessionID()])
            }
            await #expect(throws: TerminalHostError.stillRunning) {
                _ = try await host.switchSurface(other.id, to: .tui, operationID: UUID(), draft: nil)
            }
            let switched = try await host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
            #expect(switched.recordID == source.recordID)
            #expect(switched.id != source.id)
            f.service.releaseInterrupt()
            try await endingOther.value
            try await eventually { await self.session(f, other.id)?.process.isLive == false }
            #expect(await session(f, switched.id)?.process.isLive == true)
        }
    }

    @Test func staleEndForEarlierLifetimesCannotInterruptTheCurrentSurface() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a"
        )
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            let tui = try await f.host.switchSurface(
                source.id, to: .tui, operationID: UUID(), draft: nil
            )
            let current = try await f.host.switchSurface(
                tui.id, to: .conversation, operationID: UUID(), draft: nil
            )
            #expect(current.recordID == source.recordID)
            for stale in [source.id, tui.id] {
                do {
                    try await f.host.terminate(stale)
                    Issue.record("A stale lifetime End was accepted")
                } catch {
                    #expect(error as? TerminalHostError == .notRunning)
                }
            }
            #expect(await session(f, current.id)?.process.isLive == true)
            #expect(try !f.service.events().contains { $0.hasPrefix("interrupt:") })
            #expect(try f.store.record(id: source.recordID ?? SessionRecordID())?.terminal.id == current.id)
            #expect(try f.store.count() == 1)
        }
    }

    @Test func duplicateEndCannotRemoveTheActiveEndFence() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a", tuiReportDelay: 20
        )
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            let host = f.host
            let switching = Task {
                try await host.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
            }
            try await eventually { try f.service.events().contains { $0.hasPrefix("tui-argv:") } }
            let first = Task { try await host.terminate(source.id) }
            let second = Task { try await host.terminate(source.id) }
            let firstResult = await first.result
            let secondResult = await second.result
            let results = [firstResult, secondResult]
            #expect(results.filter { if case .success = $0 { true } else { false } }.count == 1)
            let failures = results.compactMap { result -> TerminalHostError? in
                if case .failure(let error) = result { return error as? TerminalHostError }
                return nil
            }
            #expect(failures.count == 1)
            #expect(failures.first == .stillRunning || failures.first == .notRunning)
            _ = await switching.result
            try await eventually {
                await self.session(f, source.id)?.process.isLive == false
            }
            #expect(await session(f, source.id)?.process.isLive == false)
            #expect(try f.store.count() == 1)
        }
    }

    @Test func heldHandshakeKeepsTUIUntilTheCurrentReceipt() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a", sseHold: true
        )
        try await withFixture(fixture) { f in
            let source = try await createTUI(f)
            let recordID = try #require(source.recordID)
            let host = f.host
            let switching = Task {
                try await host.switchSurface(source.id, to: .conversation, operationID: UUID(), draft: nil)
            }
            try await eventually(timeout: .seconds(10)) {
                try f.service.events().contains("sse-held")
            }
            try await Task.sleep(for: .milliseconds(500))
            #expect(await session(f, source.id)?.process.isLive == true)
            #expect(try !f.service.events().contains("tui-exit"))
            #expect(try !f.service.events().contains { $0.hasPrefix("interrupt:") })
            #expect(try f.store.record(id: recordID)?.terminal.id == source.id)
            f.service.releaseSSE()
            let switched = try await switching.value
            #expect(switched.surface == .conversation)
            try await eventually(timeout: .seconds(10)) {
                try f.service.events().contains("tui-exit")
            }
        }
    }

    @Test func failedSelectedContextReadKeepsTUI() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a", contextFailID: "ses-a"
        )
        try await withFixture(fixture) { f in
            let source = try await createTUI(f)
            do {
                _ = try await f.host.switchSurface(
                    source.id, to: .conversation, operationID: UUID(), draft: nil
                )
                Issue.record("A failed selected-context read was accepted")
            } catch {
                #expect(error is TerminalHostError)
            }
            #expect(await session(f, source.id)?.process.isLive == true)
            #expect(try !f.service.events().contains("tui-exit"))
            #expect(try !f.service.events().contains { $0.hasPrefix("interrupt:") })
            #expect(try f.store.count() == 1)
        }
    }

    @Test func childRouteRejectsBeforeCommitKeepingTUI() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a", tuiChild: "ses-a1"
        )
        try await withFixture(fixture) { f in
            let source = try await createTUI(f)
            let recordID = try #require(source.recordID)
            do {
                _ = try await f.host.switchSurface(
                    source.id, to: .conversation, operationID: UUID(), draft: nil
                )
                Issue.record("A child route was silently replaced by Home")
            } catch let error as TerminalHostError {
                guard case .launchFailed(let reason) = error else {
                    Issue.record("The child-route refusal lost its reason: \(error)"); return
                }
                #expect(!reason.isEmpty)
            }
            #expect(await session(f, source.id)?.process.isLive == true)
            #expect(try !f.service.events().contains("tui-exit"))
            #expect(try !f.service.events().contains { $0.hasPrefix("interrupt:") })
            #expect(try f.store.count() == 1)
            #expect(try f.store.record(id: recordID)?.terminal.id == source.id)
        }
    }

    @Test func unknownChildRouteCannotBecomeASelection() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a",
            tuiChild: "ses-foreign1", tuiChildKnown: false
        )
        try await withFixture(fixture) { f in
            let source = try await createTUIStarted(f)
            try await Task.sleep(for: .milliseconds(300))
            do {
                _ = try await f.host.switchSurface(
                    source.id, to: .conversation, operationID: UUID(), draft: nil
                )
                Issue.record("An unverified child route was accepted")
            } catch {
                #expect(error is TerminalHostError)
            }
            #expect(await session(f, source.id)?.process.isLive == true)
            #expect(try !f.service.events().contains("tui-exit"))
            #expect(try !f.service.events().contains { $0.hasPrefix("interrupt:") })
            #expect(try f.store.count() == 1)
        }
    }

    @Test func completedSwitchOperationRejectsAConflictingRequestAndKeepsItsResult() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a"
        )
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            let operationID = UUID()
            let switched = try await f.host.switchSurface(
                source.id, to: .tui, operationID: operationID, draft: nil
            )
            let retry = try await f.host.switchSurface(
                source.id, to: .tui, operationID: operationID, draft: nil
            )
            #expect(retry.id == switched.id)
            let conflicts: [(TerminalSessionID, OpenCodeSurface, String?)] = [
                (switched.id, .conversation, nil),
                (source.id, .tui, "different draft"),
            ]
            for (id, target, draft) in conflicts {
                do {
                    _ = try await f.host.switchSurface(id, to: target, operationID: operationID, draft: draft)
                    Issue.record("A completed operation ID was reused for a conflicting request")
                } catch {
                    #expect(error is TerminalHostError)
                }
            }
            #expect(await session(f, switched.id)?.process.isLive == true)
            #expect(try f.store.count() == 1)
        }
    }

    @Test func activeSwitchOperationRejectsAConflictingDraft() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a", tuiReportDelay: 0.8
        )
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            let operationID = UUID()
            let host = f.host
            let original = Task {
                try await host.switchSurface(source.id, to: .tui, operationID: operationID, draft: nil)
            }
            try await eventually { try f.service.events().contains { $0.hasPrefix("tui-argv:") } }
            do {
                _ = try await f.host.switchSurface(
                    source.id, to: .tui, operationID: operationID, draft: "conflict"
                )
                Issue.record("An active operation ID accepted a different draft")
            } catch {
                #expect(error is TerminalHostError)
            }
            let switched = try await original.value
            #expect(await session(f, switched.id)?.process.isLive == true)
            #expect(try f.store.count() == 1)
        }
    }

    @Test func switchAndRecoveryOperationKindsCannotReuseTheSharedCache() async throws {
        let fixture = try await Self.make(
            history: ["ses-a", "ses-b"], tuiTabs: ["ses-a"], tuiSelected: "ses-a"
        )
        try await withFixture(fixture) { f in
            let recoveryID = UUID()
            let recovered = try await seedConversation(
                f, tabs: ["ses-a"], selected: "ses-a", operationID: recoveryID
            )
            do {
                _ = try await f.host.switchSurface(
                    recovered.id, to: .tui, operationID: recoveryID, draft: nil
                )
                Issue.record("A recovery result was reused as a surface switch")
            } catch {
                #expect(error is TerminalHostError)
            }

            let switchID = UUID()
            let switched = try await f.host.switchSurface(
                recovered.id, to: .tui, operationID: switchID, draft: nil
            )
            do {
                _ = try await f.host.recover(
                    switched.id, configuration: nil, operationID: switchID, target: nil
                )
                Issue.record("A surface switch result was reused as a recovery")
            } catch {
                #expect(error is TerminalHostError)
            }
            #expect(await session(f, switched.id)?.process.isLive == true)
            #expect(try f.store.count() == 1)
        }
    }

    @Test(arguments: [true, false]) func orderedTurnSurvivesSurfaceSwitches(endWhileTUI: Bool) async throws {
        let fixture = try await Self.make(mode: "wire", history: ["ses-a"], tuiTabs: ["ses-a"],
            tuiSelected: "ses-a", activeSession: "ses-a", sseTurn: true, sseHold: true, sseTurnHold: true)
        try await withFixture(fixture) { f in
            let original = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            f.service.releaseSSE()
            try await waitForActivity(f, original.id, agent: .working)
            try await eventually { try f.service.events().contains("turn-start-written") }
            let tui = try await f.host.switchSurface(original.id, to: .tui, operationID: UUID(), draft: nil)
            func expectEnd(_ id: TerminalSessionID) async throws {
                try await eventually {
                    await session(f, id)?.activity?.status.lastTurnResult?.outcome == "v2:event:evt_turn_end"
                }
            }
            if endWhileTUI {
                f.service.releaseTurn()
                try await expectEnd(tui.id)
            }
            let gui = try await f.host.switchSurface(tui.id, to: .conversation, operationID: UUID(), draft: nil)
            if !endWhileTUI { f.service.releaseTurn() }
            try await expectEnd(gui.id)
            #expect(try f.service.events().filter { $0 == "get:/api/event" }.count == 1)
        }
    }

    @Test(arguments: ["wire-gap", "wire-foreign"])
    func ownerOrTransportLossDoesNotPublishUnpairedEnd(mode: String) async throws {
        let fixture = try await Self.make(mode: mode, history: ["ses-a"], activeSession: "ses-a",
            sseTurn: true, sseHold: true, sseTurnHold: true)
        try await withFixture(fixture) { f in
            let original = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            f.service.releaseSSE()
            try await eventually { try f.service.events().contains("turn-start-written") }
            f.service.releaseTurn()
            try await eventually { try f.service.events().contains("unpaired-end-written") }
            let registry = try #require(await f.local.openCodeServicesForTesting())
            let ticket = try await f.local.conversationServiceTicket(original.id)
            let reader = try #require(await registry.generationEvents(ticket))
            try await eventually { await reader.boundRoot(ticket) == nil }
            #expect(await reader.outcome(ticket) == nil)
            #expect(await session(f, original.id)?.activity?.status.lastTurnResult == nil)
        }
    }

    @Test func heldKnownTUIResultSurvivesCommittedPublicationRepair() async throws {
        let root = HarnessSessionID("ses-a")
        let fixture = try await Self.make(mode: "wire", history: [root.rawValue], tuiTabs: [root.rawValue],
            tuiSelected: root.rawValue, activeSession: root.rawValue, sseTurn: true, sseHold: true,
            sseTurnHold: true, managed: true)
        try await withFixture(fixture) { f in
            let source = try await createTUI(f, resume: root)
            let registry = try #require(await f.local.openCodeServicesForTesting())
            let ticket = try #require(await registry.boundTicket(for: source.id))
            let reader = try #require(await registry.generationEvents(ticket))
            let operation = UUID(), gate = ReviewGate(), host = f.host
            f.service.releaseSSE()
            try await eventually { try f.service.events().contains("turn-start-written") }
            await host.setManagedSurfacePublicationBarrierForTesting { _ in
                await gate.pauseOnce()
                throw FixtureFailure.unavailable
            }
            let task = Task { try await host.switchSurface(source.id, to: .conversation, operationID: operation, draft: nil) }
            await gate.waitForArrival()
            do {
                f.service.releaseTurn()
                try await eventually { await reader.outcome(ticket)?.outcome == "v2:event:evt_turn_end" }
                #expect(await f.local.surfaceSession(source.id)?.activity?.status.lastTurnResult == nil)
            } catch {
                await gate.release()
                _ = await task.result
                throw error
            }
            await gate.release()
            if case .success = await task.result { Issue.record("the publication failure was not injected") }
            await host.setManagedSurfacePublicationBarrierForTesting(nil)
            let gui = try await host.switchSurface(source.id, to: .conversation, operationID: operation, draft: nil)
            try await eventually { await session(f, gui.id)?.activity?.status.lastTurnResult?.outcome == "v2:event:evt_turn_end" }
            let result = await session(f, gui.id)?.activity?.status.lastTurnResult
            let repeated = try await host.switchSurface(source.id, to: .conversation, operationID: operation, draft: nil)
            #expect(repeated.id == gui.id)
            #expect(await session(f, gui.id)?.activity?.status.lastTurnResult == result)
            #expect(try f.service.events().filter { $0 == "get:/api/event" }.count == 1)
        }
    }

    @Test func heldResultReturnsOnlyToTheLiveOriginalOnRollback() async throws {
        let fixture = try await Self.make(mode: "wire", history: ["ses-a", "ses-b"], tuiTabs: ["ses-a"],
            tuiSelected: "ses-a", activeSession: "ses-a", tuiReportDelay: 0.8, sseTurn: true, sseHold: true,
            sseTurnHold: true, controlRejectKinds: ["open"])
        try await withFixture(fixture) { f in
            let original = try await seedConversation(f, tabs: ["ses-a", "ses-b"], selected: "ses-a")
            f.service.releaseSSE()
            try await eventually { try f.service.events().contains("turn-start-written") }
            let host = f.host
            let switching = Task { try await host.switchSurface(original.id, to: .tui, operationID: UUID(), draft: nil) }
            do {
                try await eventually { try f.service.events().contains { $0.hasPrefix("tui-argv:") } }
                f.service.releaseTurn()
            } catch {
                switching.cancel()
                _ = await switching.result
                throw error
            }
            if case .success = await switching.result { Issue.record("tab restoration unexpectedly committed") }
            try await eventually { await session(f, original.id)?.activity?.status.lastTurnResult?.outcome == "v2:event:evt_turn_end" }
            #expect(await host.sessions().filter { $0.activity?.status.lastTurnResult?.outcome == "v2:event:evt_turn_end" }.map(\.id) == [original.id])
        }
    }

    @Test func guiResultCarriesIntoTuiOnTheSameRoot() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a", sseTurn: true
        )
        try await withFixture(fixture) { f in
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            try await eventually(timeout: .seconds(10)) {
                await session(f, source.id)?.activity?.status.lastTurnResult != nil
            }
            let sourceSession = try #require(await session(f, source.id))
            let carried = try #require(sourceSession.activity?.status.lastTurnResult)
            let floor = sourceSession.activity?.status.attentionSequence ?? 0
            let switched = try await f.host.switchSurface(
                source.id, to: .tui, operationID: UUID(), draft: nil
            )
            let committed = try #require(await session(f, switched.id))
            #expect(committed.activity?.status.lastTurnResult == carried)
            #expect(committed.activity?.status.lastTurnDuration == carried.duration)
            #expect((committed.activity?.status.attentionSequence ?? 0) >= floor)
            let attachment = try await f.host.attach(switched.id, openCodeNativeTabsRevision: 1)
            let tabs = try #require(committed.openCodeNativeTabs)
            try await f.host.performOpenCodeTabOperation(
                switched.id, attachmentID: attachment.id, bridgeID: tabs.bridgeID,
                layoutGeneration: tabs.snapshot.layoutGeneration,
                operation: .select(HarnessSessionID("ses-a"))
            )
            try await eventually(timeout: .seconds(5)) {
                guard let current = await session(f, switched.id),
                      let currentTabs = current.openCodeNativeTabs else { return false }
                return currentTabs.reportSequence > tabs.reportSequence
            }
            let afterHeartbeat = try #require(await session(f, switched.id))
            #expect(afterHeartbeat.activity?.status.lastTurnResult == carried)
            #expect(afterHeartbeat.activity?.status.lastTurnDuration == carried.duration)
        }
    }

    @Test func tuiResultCarriesIntoConversationOnTheSameRoot() async throws {
        let fixture = try await Self.make(
            history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a",
            tuiOutcome: true, commentInterval: 0.3
        )
        try await withFixture(fixture) { f in
            let source = try await createTUI(f)
            try await eventually(timeout: .seconds(10)) {
                await session(f, source.id)?.activity?.status.lastTurnResult != nil
            }
            let sourceSession = try #require(await session(f, source.id))
            let carried = try #require(sourceSession.activity?.status.lastTurnResult)
            let switched = try await f.host.switchSurface(
                source.id, to: .conversation, operationID: UUID(), draft: nil
            )
            let committed = try #require(await session(f, switched.id))
            #expect(committed.activity?.status.lastTurnResult == carried)
            #expect(committed.activity?.status.lastTurnDuration == carried.duration)
            let initial = committed.openCodeNativeTabs?.reportSequence ?? 0
            try await eventually(timeout: .seconds(5)) {
                guard let current = await session(f, switched.id),
                      let tabs = current.openCodeNativeTabs else { return false }
                return tabs.reportSequence > initial
            }
            let afterHeartbeat = try #require(await session(f, switched.id))
            #expect(afterHeartbeat.activity?.status.lastTurnResult == carried)
            #expect(afterHeartbeat.activity?.status.lastTurnDuration == carried.duration)
        }
    }

    @Test func switchRequiresControl() async throws {
        let fixture = try await Self.make(history: ["ses-a"], tuiTabs: ["ses-a"], tuiSelected: "ses-a", rpc: true)
        try await withFixture(fixture) { f in
            let remote = try #require(f.remote)
            let source = try await seedConversation(f, tabs: ["ses-a"], selected: "ses-a")
            let controller = try await remote.attachConversation(source.id)
            let viewer = RemoteTerminalHost(paths: try HostServicePaths(namespace: "rpc", base: f.base))
            let reader = try await viewer.attachConversation(source.id)
            do {
                _ = try await viewer.switchSurface(source.id, to: .tui, operationID: UUID(), draft: nil)
                Issue.record("A non-controlling switch was accepted")
            } catch {
                #expect(error as? TerminalHostError == .launchFailed(Self.readOnlyReason))
            }
            #expect(await session(f, source.id)?.surface == .conversation)
            #expect(try !f.service.events().contains { $0.hasPrefix("tui-argv:") })
            await viewer.disconnect()
            withExtendedLifetime((controller, reader)) {}
        }
    }

    @Test func endAndForgetReviewNeverEndsACommittedSuccessor() async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", managed: true)
        try await withFixture(fixture) { f in
            let source = try await createTUI(f)
            let review = try #require(try await f.host.reviewEndAndForget(source.id))
            let replacement = try await f.host.switchSurface(
                source.id, to: .conversation, operationID: UUID(), draft: nil)
            let before = try #require(await session(f, replacement.id))

            await #expect(throws: TerminalHostError.endAndForget(.staleReview)) {
                try await f.host.endAndForget(review)
            }

            let after = try #require(await session(f, replacement.id))
            #expect(after == before)
            #expect(try f.store.record(terminalID: replacement.id) != nil)
        }
    }

    @Test func endAndForgetRoundTripsThroughCapabilityAndRemoteRPC() async throws {
        let fixture = try await Self.make(history: ["ses_root"], tuiTabs: ["ses_root"],
            tuiSelected: "ses_root", rpc: true, managed: true)
        try await withFixture(fixture) { f in
            let remote = try #require(f.remote)
            _ = await remote.sessions()
            let source = try await createTUI(f)
            #expect(await remote.runtimeInfo()?.supportsEndAndForget == true)
            let review = try #require(try await remote.reviewEndAndForget(source.id))

            try await remote.endAndForget(review)

            #expect(try f.store.record(terminalID: source.id) == nil)
            let remoteSessions = await remote.sessions()
            #expect(!remoteSessions.contains { $0.id == source.id })
        }
    }
}

    private enum UnixFixtureFailure: Error { case unavailable }

    /// An external writer of the Host-only file; app saves do not touch it.
    private final class MessagingPreferencesFixture {
        let directory: URL
        let store: PreferencesStore

        init(_ enabled: Bool) throws {
            directory = URL(fileURLWithPath: "/private/tmp/mhp-"
                + UUID().uuidString.prefix(8))
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            store = PreferencesStore(directory: directory)
            try write(enabled)
        }

        func write(_ enabled: Bool) throws {
            let file = directory.appendingPathComponent("agent-messaging-peer-answers")
            try Data("\(enabled)\n".utf8).write(to: file, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: file.path)
        }

        func close() { try? FileManager.default.removeItem(at: directory) }
    }

    private actor AsyncTestGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var opened = false

        func wait() async {
            if opened { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func open() {
            opened = true
            continuation?.resume()
            continuation = nil
        }
    }

    private func connectUnixSocket(_ url: URL) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw UnixFixtureFailure.unavailable }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(url.path.utf8) + [0]
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { close(fd); throw UnixFixtureFailure.unavailable }
        return fd
    }

    private func writeUnixFrame(_ request: ClaudePermissionIngress.Request, to fd: Int32) throws {
        var data = try JSONEncoder().encode(request)
        data.append(0x0A)
        var offset = 0
        while offset < data.count {
            let sent = data.withUnsafeBytes {
                Darwin.send(fd, $0.baseAddress!.advanced(by: offset), data.count - offset, 0)
            }
            if sent > 0 { offset += sent }
            else if sent < 0 && errno == EINTR { continue }
            else { throw UnixFixtureFailure.unavailable }
        }
    }

    private func readUnixFrame(_ fd: Int32, until deadline: ContinuousClock.Instant) throws
        -> ClaudePermissionIngress.Reply {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4_096)
        while ContinuousClock.now < deadline {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let frame = Data(buffer[..<newline])
                return try JSONDecoder().decode(
                    ClaudePermissionIngress.Reply.self, from: frame)
            }
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, 50)
            if ready > 0 {
                let count = recv(fd, &chunk, chunk.count, 0)
                if count > 0 { buffer.append(contentsOf: chunk.prefix(count)) }
                else { break }
            } else if ready < 0 && errno != EINTR { break }
        }
        throw UnixFixtureFailure.unavailable
    }

#endif
