#if canImport(Darwin)
import Foundation
import CSQLite
import MuxHavenCore
import MuxHavenIngress
import Testing
@testable import MuxHavenHost

@Suite(.serialized, .timeLimit(.minutes(2)))
struct OpenCodeConversationSurfaceTests {
    private enum FixtureFailure: Error { case capture, timeout }
    private struct SimulatedCrash: Error {}

    @Test func homeSubmitBindsTheCreatedRootToTheCurrentReader() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5")
        let local = try makeLocal(fixture)
        do {
            let terminal = try await local.createConversation(.init(workingDirectory: fixture.root.path))
            let ticket = try await local.conversationServiceTicket(terminal.id)
            let registry = try #require(await local.openCodeServicesForTesting())
            let reader = try #require(await registry.generationEvents(ticket))
            #expect(await reader.boundRoot(ticket) == nil)
            let attachment = try await local.attachConversation(terminal.id)
            try await local.performConversationAction(terminal.id, attachmentID: attachment.id, requestSequence: 1,
                action: .send(text: "fixture", files: [], requestID: UUID()))
            #expect(await reader.boundRoot(ticket) == .init(session: HarnessSessionID("ses_home"),
                directory: fixture.root.resolvingSymlinksInPath().standardizedFileURL.path))
            #expect(try fixture.events().contains("interrupt:/api/session/ses_home/prompt"))
            #expect(try fixture.events().filter { $0 == "get:/api/event" }.count == 1)
        } catch {
            await close(local)
            throw error
        }
        await close(local)
    }

    private func environment(_ fixture: OpenCodeServiceFixture) -> [String: String] {
        var environment = fixture.environment
        environment["PATH"] = fixture.root.path + ":/usr/bin:/bin"
        return environment
    }

    /// Records the exact effective environment handed to the shared-service snapshot
    /// capture, without logging secret values.
    private final class EnvironmentRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [[String: String]] = []
        func record(_ environment: [String: String]) { lock.withLock { values.append(environment) } }
        var all: [[String: String]] { lock.withLock { values } }
        var last: [String: String]? { lock.withLock { values.last } }
    }

    /// The only replaced external boundary in the keep-awake regression: the
    /// process-wide IOKit power assertion.
    private final class KeepAwakeAssertionSpy: IdleSleepAsserting, @unchecked Sendable {
        private let lock = NSLock()
        private var acquireCount = 0
        private var releaseCount = 0

        var acquisitions: Int { lock.withLock { acquireCount } }
        var releases: Int { lock.withLock { releaseCount } }

        func acquire(reason: String) -> Bool {
            lock.withLock {
                acquireCount += 1
                return true
            }
        }

        func release() { lock.withLock { releaseCount += 1 } }
    }

    private func makeLocal(
        _ fixture: OpenCodeServiceFixture,
        loginShell: String? = "/bin/sh",
        loginCapture: @escaping @Sendable (String, String, Duration) async throws -> [String: String] = { _, _, _ in
            throw FixtureFailure.capture
        },
        hook: URL? = nil,
        environment overrideEnvironment: [String: String]? = nil,
        recorder: EnvironmentRecorder? = nil,
        agentMessaging: Bool = false,
        generation: UUID = UUID()
    ) throws -> LocalTerminalHost {
        let systemDirectory = fixture.root.appendingPathComponent("system")
        // HostRuntime requires every ancestor of its instance directory to be mode 700 and
        // owned by the test user. The current test runner's TMPDIR is per-process and 700,
        // so the fixed short base keeps Unix socket paths inside sun_path after the private
        // instance name is appended.
        let runtimeBase = try PrivateRuntimeDirectory.prepare(
            at: URL(fileURLWithPath: "/tmp/mh9-runtime")
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtimeBase.path)
        return LocalTerminalHost(
            configuration: HostConfiguration(
                hookExecutable: hook,
                shellIntegration: false,
                agentMessaging: agentMessaging,
                runtimeBase: runtimeBase
            ),
            monitorSession: .shared,
            generation: generation,
            environment: overrideEnvironment ?? environment(fixture),
            repositoryExecutable: URL(fileURLWithPath: "/usr/bin/git"),
            loginShell: loginShell,
            loginEnvironmentCapture: loginCapture,
            captureOpenCodeService: { runtime, captureEnvironment, directory in
                recorder?.record(captureEnvironment)
                return try OpenCodeServiceSnapshot.capture(
                    runtime: runtime,
                    environment: captureEnvironment,
                    workingDirectory: directory,
                    until: .now + .seconds(2),
                    systemDirectory: systemDirectory,
                    preferenceSources: []
                )
            }
        )
    }

    private func makeStore(_ fixture: OpenCodeServiceFixture) throws -> SessionStore {
        let directory = fixture.root.appendingPathComponent("store-" + UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        return try SessionStore(directory: directory)
    }

    private func makePersistent(
        _ fixture: OpenCodeServiceFixture,
        local: LocalTerminalHost? = nil
    ) throws -> (host: PersistentTerminalHost, store: SessionStore, local: LocalTerminalHost) {
        let resolved: LocalTerminalHost
        if let local {
            resolved = local
        } else {
            resolved = try makeLocal(fixture)
        }
        let store = try makeStore(fixture)
        let host = try PersistentTerminalHost(
            local: resolved,
            store: store,
            recoveryValidator: { _, _ in }
        )
        return (host, store, resolved)
    }

    private func close(_ host: PersistentTerminalHost) async {
        let live = await host.sessions().filter(\.process.isLive).map(\.id)
        if !live.isEmpty { try? await host.terminateForQuit(live) }
        await host.shutdown()
    }

    private func close(_ local: LocalTerminalHost) async {
        let live = await local.sessions().filter(\.process.isLive).map(\.id)
        if !live.isEmpty { try? await local.terminateForQuit(live) }
        await local.shutdown()
    }

    private func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while try await !condition() {
            guard ContinuousClock.now < deadline else { throw FixtureFailure.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func createRegistersRunningRecordWithSurface() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let (host, _, _) = try makePersistent(fixture)
        do {
            let session = try await host.createConversation(OpenCodeConversationRequest(workingDirectory: fixture.root.path))
            #expect(session.surface == .conversation)
            #expect(session.harness == .opencode)
            #expect(session.process == .running)
            #expect(session.recordID != nil)
            let catalogue = await host.sessions()
            #expect(catalogue.contains { $0.id == session.id && $0.surface == .conversation })
            try await host.terminateForQuit([session.id])
        } catch {
            await close(host)
            throw error
        }
        await host.shutdown()
    }

    @Test func explicitConversationCreateIdentityJoinsAndRejectsChangedInput() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let (host, _, _) = try makePersistent(fixture)
        let operationID = UUID()
        let request = OpenCodeConversationRequest(workingDirectory: fixture.root.path)
        do {
            async let one = host.createConversation(request, operationID: operationID)
            async let two = host.createConversation(request, operationID: operationID)
            let (first, second) = try await (one, two)
            #expect(first.id == second.id)
            #expect(await host.sessions().count == 1)
            var changed = request
            changed.metadata = SessionMetadata(customName: "different")
            await #expect(throws: (any Error).self) {
                _ = try await host.createConversation(changed, operationID: operationID)
            }
            #expect(await host.sessions().count == 1)
        } catch { await close(host); throw error }
        await close(host)
    }

    @Test func pinnedAutomationDraftRoutesThroughTheDrainingOwnerNotTheOldActivePeer() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "wire", version: "2.4.3")
        let directoryFixture = try HostDirectoryFixture()
        defer { directoryFixture.remove() }
        let directory = try directoryFixture.store()
        let ownerBuild = try directoryFixture.key(), oldBuild = try directoryFixture.key()
        let old = try ScriptedHostPeer(supportsConversation: [true], managed: true,
            surfaceLifecycleRevision: 1, automationsRevision: 1,
            buildIdentity: .init(version: "old", build: "1", hostBuild: .init(key: oldBuild, inputsSchema: 1)))
        defer { old.stop() }
        let store = try SessionStore(directory: fixture.root.appendingPathComponent("managed"),
            managed: true, namespace: directoryFixture.namespace)
        let generation = UUID()
        let local = try makeLocal(fixture, generation: generation)
        let policy = ManagedHostPolicy(directory: directory, build: ownerBuild,
            reference: .init(hostID: store.hostID, generation: generation))
        let host = try PersistentTerminalHost(local: local, store: store, generation: generation, policy: policy)
        let ownerPaths = try HostServicePaths(namespace: "pinned." + UUID().uuidString, base: URL(fileURLWithPath: "/private/tmp"))
        let server = HostRPCServer(host: host, paths: ownerPaths,
            buildIdentity: .init(version: "owner", build: "1", hostBuild: .init(key: ownerBuild, inputsSchema: 1)))
        let facade = MultiplexedTerminalHost(directory: directory, catalogueBase: fixture.root, connect: { record in
            RemoteTerminalHost(paths: record.key == ownerBuild ? ownerPaths : old.paths,
                               ensureService: { throw TerminalHostError.notRunning })
        })
        do {
            try await directory.register(directoryFixture.runtime(key: ownerBuild, hostID: store.hostID))
            try await directory.register(directoryFixture.runtime(key: oldBuild, hostID: old.hostIdentity))
            try await directory.activate(ownerBuild, order: directoryFixture.order(), expectedRevision: 0, explicit: true)
            try await policy.publishExecutingGeneration()
            let original = try await host.createConversation(.init(workingDirectory: fixture.root.path))
            let ticket = try await local.conversationServiceTicket(original.id)
            try server.start()
            let before = try await directory.snapshot()
            try await directory.activate(oldBuild, order: directoryFixture.order(), expectedRevision: before.revision, explicit: true)
            _ = await facade.sessions()
            let active = try #require(await facade.runtimeInfo())
            #expect(active.hostID == old.hostIdentity)
            #expect(active.supportsConversation && !active.supportsPinnedAutomationDraft)
            let oldGeneration = try #require(active.generation)
            let root = fixture.root.path
            let service = OpenCodeAutomationService(hostID: store.hostID, hostGeneration: generation,
                serviceGeneration: ticket.serviceGeneration, version: "2.4.3", serverDirectory: root)
            let absent = OpenCodeAutomationService(hostID: store.hostID, hostGeneration: generation,
                serviceGeneration: UUID(), version: service.version, serverDirectory: root)
            let staleOwner = OpenCodeAutomationService(hostID: store.hostID, hostGeneration: UUID(),
                serviceGeneration: ticket.serviceGeneration, version: service.version, serverDirectory: root)
            let unsupported = OpenCodeAutomationService(hostID: old.hostIdentity, hostGeneration: oldGeneration,
                serviceGeneration: UUID(), version: service.version, serverDirectory: root)
            for invalid in [absent, staleOwner, unsupported] {
                let operationID = UUID()
                await #expect(throws: (any Error).self) {
                    _ = try await facade.createPinnedAutomationDraft(in: root, service: invalid, operationID: operationID)
                }
                #expect(try store.operation(id: operationID) == nil)
                #expect(try await directory.allocation(id: operationID) == nil)
            }
            #expect(await local.sessions().map(\.id) == [original.id])

            let operationID = UUID()
            let draft = try await facade.createPinnedAutomationDraft(in: root, service: service, operationID: operationID)
            let operation = try #require(try store.operation(id: operationID))
            let route = try #require(await directory.route(operation.recordID))
            #expect(route.current == .init(host: policy.reference, terminalID: draft.id))
            #expect(await facade.sessions().contains(where: { $0.id == draft.id && $0.surface == .conversation }))
            #expect(try await local.conversationServiceTicket(draft.id).serviceGeneration == ticket.serviceGeneration)
            #expect(try store.conversationRestoration(terminalID: draft.id)?.tabs == [])
            #expect(try fixture.events().allSatisfy { !$0.contains("/prompt") })
            #expect(old.count("createPinnedAutomationDraft") == 0)
            #expect(old.count("createConversation") == 0)
        } catch {
            await facade.disconnect()
            server.stop()
            await close(host)
            throw error
        }
        await facade.disconnect()
        server.stop()
        await close(host)
    }

    @Test func managedConversationCreateBindsRequestAndPublishesOneRoute() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let directoryFixture = try HostDirectoryFixture()
        defer { directoryFixture.remove() }
        let build = try directoryFixture.key()
        let store = try SessionStore(directory: fixture.root.appendingPathComponent("managed"),
            managed: true, namespace: directoryFixture.namespace)
        let directory = try directoryFixture.store()
        let runtime = directoryFixture.runtime(key: build, hostID: store.hostID)
        try await directory.register(runtime)
        try await directory.activate(build, order: directoryFixture.order(), expectedRevision: 0, explicit: true)
        let generation = UUID()
        let local = try makeLocal(fixture, generation: generation)
        let policy = ManagedHostPolicy(directory: directory, build: build,
            reference: .init(hostID: store.hostID, generation: generation))
        try await policy.publishExecutingGeneration()
        let host = try PersistentTerminalHost(local: local, store: store, generation: generation, policy: policy)
        let id = UUID(), request = OpenCodeConversationRequest(workingDirectory: fixture.root.path)
        do {
            let created = try await host.createConversation(request, operationID: id)
            let again = try await host.createConversation(request, operationID: id)
            #expect(created.id == again.id)
            let operation = try #require(try store.operation(id: id))
            #expect(operation.terminalID == created.id)
            #expect(operation.intent == (try SessionStore.operationIntent(for: request)))
            let route = try #require(await directory.route(operation.recordID))
            #expect(route.current.terminalID == created.id)
            #expect(route.current.host == policy.reference)
            let ticket = try await local.conversationServiceTicket(created.id)
            #expect(ticket.hostGeneration == generation)
            #expect(ticket.serviceGeneration != generation)
            #expect(try store.recordForRoute(route).terminal.id == created.id)
            #expect(try store.conversationRestoration(terminalID: created.id)?.tabs == [])
            let review = try await host.reviewForUpgrade(recordID: operation.recordID, restoration: nil)
            guard case .openCodeConversation(let restoration) = review.restoration else {
                Issue.record("A Home conversation must not become a PTY restoration")
                await host.shutdown()
                return
            }
            #expect(restoration.tabs.isEmpty)
            #expect(restoration.selected == nil)
            #expect(restoration.launch.bridgeID == nil)
            #expect(restoration.launch.workingDirectory == request.workingDirectory)
        } catch { await host.shutdown(); throw error }
        await host.shutdown()
    }

    @Test(arguments: [false, true])
    func managedAgentSpawnSendsOnceToItsObservedOpenCodeRoot(promptFails: Bool) async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5")
        let directoryFixture = try HostDirectoryFixture()
        defer { directoryFixture.remove() }
        let build = try directoryFixture.key()
        let store = try SessionStore(directory: fixture.root.appendingPathComponent("managed"),
            managed: true, namespace: directoryFixture.namespace)
        let directory = try directoryFixture.store()
        try await directory.register(directoryFixture.runtime(key: build, hostID: store.hostID))
        try await directory.activate(build, order: directoryFixture.order(), expectedRevision: 0, explicit: true)
        let generation = UUID()
        var fixtureEnvironment = environment(fixture)
        fixtureEnvironment["FAKE_AGENT_PROMPT"] = promptFails ? "fail" : "accept"
        let local = try makeLocal(fixture, environment: fixtureEnvironment, generation: generation)
        let policy = ManagedHostPolicy(directory: directory, build: build,
            reference: .init(hostID: store.hostID, generation: generation))
        try await policy.publishExecutingGeneration()
        let launches = EnvironmentRecorder()
        let host = try PersistentTerminalHost(local: local, store: store, generation: generation, policy: policy,
            agentLaunchAdapter: { spec, id, orchestration in
                guard let orchestration else { throw AgentOrchestrationError.unsupported }
                launches.record(["credential": orchestration.credential])
                return TerminalSession(id: id, title: "Main", workingDirectory: spec.workingDirectory,
                                       harness: .claudeCode, process: .running)
            }, agentControlPerformer: local.agentControlPerformer(store: store, policy: policy),
            agentSocketURL: URL(fileURLWithPath: "/tmp/mh-agent-test.sock"))
        let operation = UUID()
        let command = AgentCommand.spawn(directory: fixture.root.path, task: "First fixture task")
        do {
            let main = try await host.createAgentMain(.init(workingDirectory: fixture.root.path), operationID: UUID())
            let credential = try #require(launches.last?["credential"])
            _ = try await host.createAgentMain(.init(workingDirectory: fixture.root.path), operationID: UUID())
            let foreignCredential = try #require(launches.last?["credential"])
            if promptFails {
                for _ in 0..<2 {
                    await #expect(throws: AgentOrchestrationError.unavailable) {
                        try await host.agentCommand(command, credential: credential, operationID: operation)
                    }
                }
            } else {
                let reply = try await host.agentCommand(command, credential: credential, operationID: operation)
                #expect(try await host.agentCommand(command, credential: credential, operationID: operation) == reply)
                guard case .spawned = reply else { throw FixtureFailure.capture }
            }
            let children = try await host.agentCommand(.list, credential: credential, operationID: UUID())
            guard case .children(let members) = children, members.count == 1 else { throw FixtureFailure.capture }
            let child = members[0].childID
            #expect(try await host.agentCommand(.list, credential: foreignCredential, operationID: UUID()) == .children([]))
            await #expect(throws: AgentOrchestrationError.notOwned) {
                try await host.agentCommand(.status(child: child), credential: foreignCredential, operationID: UUID())
            }
            let record = try #require(try store.record(id: child))
            #expect(record.terminal.surface == .conversation)
            #expect(record.terminal.harness == .opencode)
            #expect(try store.agentChildMain(child) == main.recordID)
            let route = try #require(await directory.route(child))
            #expect(route.current.terminalID == record.terminal.id)
            let ticket = try await local.conversationServiceTicket(record.terminal.id)
            let registry = try #require(await local.openCodeServicesForTesting())
            let reader = try #require(await registry.generationEvents(ticket))
            #expect(await reader.boundRoot(ticket)?.session == HarnessSessionID("ses_home"))
            let events = try fixture.events()
            let observed = try #require(events.firstIndex(of: "get:/api/event"))
            let sent = try #require(events.firstIndex(of: "agent-prompt:correct"))
            #expect(observed < sent)
            #expect(events.filter { $0 == "interrupt:/api/session/ses_home/prompt" }.count == 1)
            #expect(events.filter { $0 == "interrupt:/api/session" }.count == 1)
        } catch { await host.shutdown(); throw error }
        await host.shutdown()
    }

    @Test(arguments: [false, true])
    func managedAgentChildRoleIsPublishedAtomicallyWithItsRecord(failCatalogueCommit: Bool) async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5")
        let directoryFixture = try HostDirectoryFixture()
        defer { directoryFixture.remove() }
        let build = try directoryFixture.key()
        let catalogue = fixture.root.appendingPathComponent("agent-child-role")
        let store = try SessionStore(directory: catalogue, managed: true,
                                     namespace: directoryFixture.namespace)
        let directory = try directoryFixture.store()
        try await directory.register(directoryFixture.runtime(key: build, hostID: store.hostID))
        try await directory.activate(build, order: directoryFixture.order(),
                                     expectedRevision: 0, explicit: true)
        let generation = UUID()
        let local = try makeLocal(fixture, generation: generation)
        let policy = ManagedHostPolicy(directory: directory, build: build,
            reference: .init(hostID: store.hostID, generation: generation))
        try await policy.publishExecutingGeneration()
        let launches = EnvironmentRecorder()
        let host = try PersistentTerminalHost(local: local, store: store, generation: generation,
            policy: policy,
            agentLaunchAdapter: { spec, id, orchestration in
                guard let orchestration else { throw AgentOrchestrationError.unsupported }
                launches.record(["credential": orchestration.credential])
                return TerminalSession(id: id, title: "Main",
                    workingDirectory: spec.workingDirectory, harness: .claudeCode, process: .running)
            }, agentControlPerformer: local.agentControlPerformer(store: store, policy: policy),
            agentSocketURL: URL(fileURLWithPath: "/tmp/mh-agent-test.sock"))
        do {
            let main = try await host.createAgentMain(
                .init(workingDirectory: fixture.root.path), operationID: UUID())
            let mainID = try #require(main.recordID)
            let credential = try #require(launches.last?["credential"])
            if failCatalogueCommit {
                let other = try await host.createAgentMain(
                    .init(workingDirectory: fixture.root.path), operationID: UUID())
                let otherID = try #require(other.recordID)
                let request = OpenCodeConversationRequest(workingDirectory: fixture.root.path,
                    metadata: .init(customName: "Agent child"))
                let id = UUID()
                try store.lock.withLock {
                    try store.execute("""
                        CREATE TEMP TRIGGER refuse_child_role BEFORE INSERT ON main.agent_members
                        WHEN NEW.role = 'child' BEGIN SELECT RAISE(ABORT, 'test rollback'); END
                        """)
                }
                await #expect(throws: SessionStoreError.self) {
                    _ = try await host.createConversation(request, operationID: id, service: nil, agentChildMain: mainID)
                }
                try store.lock.withLock { try store.execute("DROP TRIGGER refuse_child_role") }
                let started = try #require(try store.operation(id: id))
                let route = try #require(await directory.route(started.recordID))
                #expect(route.current.terminalID == started.terminalID)
                let reopened = try SessionStore(directory: catalogue, readOnly: true, managed: true,
                                                namespace: directoryFixture.namespace)
                #expect(try reopened.record(id: started.recordID) == nil)
                #expect(try reopened.agentMember(recordID: started.recordID) == nil)
                #expect(await host.conversationCreateOperations[id] == nil)
                for wrongMain: SessionRecordID? in [nil, otherID] {
                    #expect(throws: SessionStoreError.invalidRecord) {
                        try store.publishConversationCreate(id: id, request: request,
                            currentRoute: route, agentChildMain: wrongMain)
                    }
                }
                await #expect(throws: HostLifecycleIssue.staleReview) {
                    _ = try await host.createConversation(request, operationID: id)
                }
                await #expect(throws: HostLifecycleIssue.staleReview) {
                    _ = try await host.createConversation(request, operationID: id, service: nil, agentChildMain: otherID)
                }
                #expect(try reopened.record(id: started.recordID) == nil)
                #expect(try reopened.agentMember(recordID: started.recordID) == nil)
                let repaired = try await host.createConversation(request, operationID: id, service: nil, agentChildMain: mainID)
                #expect(repaired.id == started.terminalID)
                #expect(try reopened.recordForRoute(route).terminal.id == repaired.id)
                #expect(try reopened.agentChildMain(started.recordID) == mainID)
                #expect(try fixture.events().filter { $0 == "interrupt:/api/session" }.count == 1)
                await close(host)
                return
            }
            await host.setAgentChildPublicationBarrierForTesting { childID in
                // The durable record and its exact child role commit together.
                // Killing the spawn here must never recover this record as an
                // ordinary peer.
                #expect(try store.record(id: childID) != nil)
                #expect(try store.agentChildMain(childID) == mainID)
                throw SimulatedCrash()
            }
            let spawnOperation = UUID()
            await #expect(throws: SimulatedCrash.self) {
                _ = try await host.agentCommand(
                    .spawn(directory: fixture.root.path, task: "First fixture task"),
                    credential: credential, operationID: spawnOperation)
            }
            let children = try store.agentChildren(mainID: mainID)
            #expect(children.count == 1)
            let childID = try #require(children.first?.recordID)
            #expect(try store.agentMember(recordID: childID)?.role == .child)
            // The same operation repairs its publication and joins the exact
            // existing child instead of publishing or spawning a second one.
            await host.setAgentChildPublicationBarrierForTesting(nil)
            let retried = try await host.agentCommand(
                .spawn(directory: fixture.root.path, task: "First fixture task"),
                credential: credential, operationID: spawnOperation)
            #expect(retried == .spawned(childID))
            #expect(try store.agentChildren(mainID: mainID).map(\.recordID) == [childID])
            await close(host)
            let reopened = try SessionStore(directory: catalogue, readOnly: true, managed: true,
                                            namespace: directoryFixture.namespace)
            #expect(try reopened.agentChildMain(childID) == mainID)
            #expect(try reopened.record(id: childID)?.terminal.surface == .conversation)
        } catch { await close(host); throw error }
        await close(host)
    }

    @Test func directGUIConversationSendTakesControlBeforeDispatchButKeepsOtherActionsDirect() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5", pendingPermission: """
            {"id":"per_gui","sessionID":"ses_home","action":"shell","resources":["pwd"],"save":[],
             "source":{"type":"tool","id":"tool_1","messageID":"msg_a"}}
            """)
        let directoryFixture = try HostDirectoryFixture()
        defer { directoryFixture.remove() }
        let build = try directoryFixture.key()
        let store = try SessionStore(directory: fixture.root.appendingPathComponent("gui-send-control"),
            managed: true, namespace: directoryFixture.namespace)
        let directory = try directoryFixture.store()
        try await directory.register(directoryFixture.runtime(key: build, hostID: store.hostID))
        try await directory.activate(build, order: directoryFixture.order(),
                                     expectedRevision: 0, explicit: true)
        let generation = UUID()
        var fixtureEnvironment = environment(fixture)
        fixtureEnvironment["FAKE_AGENT_PROMPT"] = "hold-gui-refusal"
        let local = try makeLocal(fixture, environment: fixtureEnvironment, generation: generation)
        let policy = ManagedHostPolicy(directory: directory, build: build,
            reference: .init(hostID: store.hostID, generation: generation))
        try await policy.publishExecutingGeneration()
        let launches = EnvironmentRecorder()
        let host = try PersistentTerminalHost(local: local, store: store, generation: generation,
            policy: policy,
            agentLaunchAdapter: { spec, id, orchestration in
                guard let orchestration else { throw AgentOrchestrationError.unsupported }
                launches.record(["credential": orchestration.credential])
                return TerminalSession(id: id, title: "Main",
                    workingDirectory: spec.workingDirectory, harness: .claudeCode, process: .running)
            }, agentControlPerformer: local.agentControlPerformer(store: store, policy: policy),
            agentSocketURL: URL(fileURLWithPath: "/tmp/mh-agent-test.sock"))
        do {
            _ = try await host.createAgentMain(
                .init(workingDirectory: fixture.root.path), operationID: UUID())
            let credential = try #require(launches.last?["credential"])
            let reply = try await host.agentCommand(
                .spawn(directory: fixture.root.path, task: "First fixture task"),
                credential: credential, operationID: UUID())
            guard case .spawned(let childID) = reply else { throw FixtureFailure.capture }
            let child = try #require(try store.record(id: childID))
            let detached = try await host.attachConversation(child.terminal.id)
            await host.detach(detached.id)
            let attachment = try await host.attachConversation(child.terminal.id)
            let promptsBefore = try fixture.events().filter { $0.hasPrefix("agent-prompt:") }.count
            let guiAction = OpenCodeConversationAction.send(text: "GUI user message", files: [], requestID: UUID())
            for invalid in [UUID(), detached.id] {
                await #expect(throws: OpenCodeConversationClientError.unknownAttachment) {
                    try await host.performConversationAction(child.terminal.id, attachmentID: invalid,
                        requestSequence: 1, action: guiAction)
                }
                #expect(try store.agentTakeover(childID: childID) == false)
                _ = try await host.agentUI(.returnControl(child: childID))
            }
            #expect(try fixture.events().filter { $0.hasPrefix("agent-prompt:") }.count == promptsBefore)

            try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask {
                    for await update in attachment.updates {
                        switch update {
                        case .snapshot(_, let state) where state.bottom.permission?.id == "per_gui": return true
                        case .bottom(_, let state) where state.permission?.id == "per_gui": return true
                        default: break
                        }
                    }
                    return false
                }
                group.addTask { try await Task.sleep(for: .seconds(8)); return false }
                defer { group.cancelAll() }
                try #require(try await group.next() == true)
            }
            let arm = fixture.root.appendingPathComponent("wire-send-prep-arm")
            let releasePrep = fixture.root.appendingPathComponent("wire-send-prep-release")
            let releaseGUI = fixture.root.appendingPathComponent("wire-gui-prompt-release")
            try Data().write(to: arm)
            let agent = Task {
                try await host.agentCommand(.send(child: childID, text: "agent"), credential: credential,
                                            operationID: UUID())
            }
            do {
                try await eventually { try fixture.events().contains("send-prep-held") }
                let gui = Task {
                    try await host.performConversationAction(child.terminal.id, attachmentID: attachment.id,
                        requestSequence: 1, action: guiAction)
                }
                do {
                    try await eventually { try fixture.events().contains("gui-prompt-held") }
                    #expect(try store.agentTakeover(childID: childID))
                    try Data().write(to: releasePrep)
                    await #expect(throws: AgentOrchestrationError.userInControl) { _ = try await agent.value }
                    try Data().write(to: releaseGUI)
                    await #expect(throws: OpenCodeV2TransportError.httpStatus(500)) { try await gui.value }
                } catch {
                    try? Data().write(to: releaseGUI)
                    gui.cancel()
                    _ = await gui.result
                    throw error
                }
            } catch {
                try? Data().write(to: releasePrep)
                agent.cancel()
                _ = await agent.result
                throw error
            }
            #expect(try store.agentTakeover(childID: childID))
            #expect(try fixture.events().filter { $0.hasPrefix("agent-prompt:") }.count == promptsBefore + 1)

            // A direct GUI permission reply stays exempt even while the user holds control.
            let permissionReply = OpenCodeConversationAction.replyPermission(id: "per_gui", decision: .once, message: nil)
            try await host.performConversationAction(child.terminal.id, attachmentID: attachment.id,
                requestSequence: 2, action: permissionReply)
            #expect(try fixture.events().contains("interrupt:/api/session/ses_home/permission/per_gui/reply"))
            _ = try await host.agentUI(.returnControl(child: childID))
            try await host.performConversationAction(child.terminal.id, attachmentID: attachment.id,
                requestSequence: 1, action: guiAction)
            #expect(try store.agentTakeover(childID: childID) == false)
            #expect(try fixture.events().filter { $0.hasPrefix("agent-prompt:") }.count == promptsBefore + 1)
            try await host.performConversationAction(child.terminal.id, attachmentID: attachment.id,
                requestSequence: 3, action: permissionReply)
            #expect(try store.agentTakeover(childID: childID) == false)
        } catch { await close(host); throw error }
        await close(host)
    }

    @Test func localAgentChildSurfaceHasNoPeerMessagingSurface() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5")
        let recorder = EnvironmentRecorder()
        let local = try makeLocal(fixture, hook: try makeHook(fixture), recorder: recorder,
                                  agentMessaging: true)
        do {
            let sender = try await local.create(.init(
                executable: "/bin/sh", arguments: ["-c", "exec /bin/sleep 30"],
                environment: ["ENV": "", "BASH_ENV": ""],
                workingDirectory: fixture.root.path, title: "Peer", harness: .shell))
            let child = try await local.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.root.path),
                id: TerminalSessionID(), agentChild: true
            )
            let senderToken = try #require(await local.agentMessagingToken(for: sender.id))
            let identity = AgentMessagingIdentity.terminal(
                id: sender.id.rawValue.uuidString, credential: senderToken)
            let catalogue = await local.agentMessagingCatalogue(sender: sender.id)
            #expect(!catalogue.contains { $0.terminalID == child.id })
            let send = await local.agentMessagingRespond(to: .init(
                identity: identity,
                operation: .send(target: child.id.rawValue.uuidString, message: "not a peer")
            ))
            #expect(send.receipt?.outcome == .refused)
            #expect(send.receipt?.explanation
                == AgentMessagingReceiptText.refusal(.targetNotFound))
            let skill = try #require(await local.agentMessagingSkillForTesting())
            #expect(recorder.all.allSatisfy {
                $0["OPENCODE_CONFIG_CONTENT"]?.contains(skill.path) != true
            })
            let ticket = try await local.conversationServiceTicket(child.id)
            let registry = try #require(await local.openCodeServicesForTesting())
            #expect(await registry.agentMessageTokenForTesting(
                generation: ticket.serviceGeneration) == nil)
        } catch { await close(local); throw error }
        await close(local)
    }

    @Test func ordinaryConversationRetainsPeerMessagingLaunch() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5")
        let recorder = EnvironmentRecorder()
        let local = try makeLocal(fixture, hook: try makeHook(fixture), recorder: recorder,
                                  agentMessaging: true)
        do {
            let ordinary = try await local.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.root.path)
            )
            let sender = try await local.create(.init(
                executable: "/bin/sh", arguments: ["-c", "exec /bin/sleep 30"],
                environment: ["ENV": "", "BASH_ENV": ""],
                workingDirectory: fixture.root.path, title: "Peer", harness: .shell))
            let skill = try #require(await local.agentMessagingSkillForTesting())
            #expect(recorder.all.contains {
                $0["OPENCODE_CONFIG_CONTENT"]?.contains(skill.path) == true
            })
            let ticket = try await local.conversationServiceTicket(ordinary.id)
            let registry = try #require(await local.openCodeServicesForTesting())
            #expect(await registry.agentMessageTokenForTesting(
                generation: ticket.serviceGeneration) != nil)
            let catalogue = await local.agentMessagingCatalogue(sender: sender.id)
            #expect(catalogue.contains { $0.terminalID == ordinary.id })
        } catch { await close(local); throw error }
        await close(local)
    }

    @Test func managedAgentChildStaysOutsidePeerMessaging() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5")
        let directoryFixture = try HostDirectoryFixture()
        defer { directoryFixture.remove() }
        let build = try directoryFixture.key()
        let store = try SessionStore(directory: fixture.root.appendingPathComponent("child-messaging"),
            managed: true, namespace: directoryFixture.namespace)
        let directory = try directoryFixture.store()
        try await directory.register(directoryFixture.runtime(key: build, hostID: store.hostID))
        try await directory.activate(build, order: directoryFixture.order(), expectedRevision: 0, explicit: true)
        let generation = UUID()
        var fixtureEnvironment = environment(fixture)
        fixtureEnvironment["FAKE_AGENT_PROMPT"] = "accept"
        let recorder = EnvironmentRecorder()
        let local = try makeLocal(fixture, hook: try makeHook(fixture), environment: fixtureEnvironment,
                                  recorder: recorder, agentMessaging: true, generation: generation)
        let policy = ManagedHostPolicy(directory: directory, build: build,
            reference: .init(hostID: store.hostID, generation: generation))
        try await policy.publishExecutingGeneration()
        let launches = EnvironmentRecorder()
        let host = try PersistentTerminalHost(local: local, store: store, generation: generation, policy: policy,
            agentLaunchAdapter: { spec, id, orchestration in
                guard let orchestration else { throw AgentOrchestrationError.unsupported }
                launches.record(["credential": orchestration.credential])
                return TerminalSession(id: id, title: "Main", workingDirectory: spec.workingDirectory,
                                       harness: .claudeCode, process: .running)
            }, agentControlPerformer: local.agentControlPerformer(store: store, policy: policy),
            agentSocketURL: URL(fileURLWithPath: "/tmp/mh-agent-test.sock"))
        do {
            let sender = try await local.create(.init(
                executable: "/bin/sh", arguments: ["-c", "exec /bin/sleep 30"],
                environment: ["ENV": "", "BASH_ENV": ""],
                workingDirectory: fixture.root.path, title: "Peer", harness: .shell))
            let target = try await local.create(.init(
                executable: "/bin/sh", arguments: ["-c", "exec /bin/sleep 30"],
                environment: ["ENV": "", "BASH_ENV": ""],
                workingDirectory: fixture.root.path, title: "Target", harness: .shell))
            let main = try await host.createAgentMain(
                .init(workingDirectory: fixture.root.path), operationID: UUID())
            #expect(try store.agentChildMain(try #require(main.recordID)) == nil)
            let credential = try #require(launches.last?["credential"])
            let capturesBeforeChild = recorder.all.count
            let reply = try await host.agentCommand(
                .spawn(directory: fixture.root.path, task: "First fixture task"),
                credential: credential, operationID: UUID()
            )
            guard case .spawned(let childID) = reply else { throw FixtureFailure.capture }
            let childRecord = try #require(try store.record(id: childID))
            let child = childRecord.terminal
            let senderToken = try #require(await local.agentMessagingToken(for: sender.id))
            let identity = AgentMessagingIdentity.terminal(
                id: sender.id.rawValue.uuidString, credential: senderToken)
            let catalogue = await local.agentMessagingCatalogue(sender: sender.id)
            #expect(!catalogue.contains { $0.terminalID == child.id })
            #expect(catalogue.contains { $0.terminalID == target.id })
            let send = await local.agentMessagingRespond(to: .init(
                identity: identity,
                operation: .send(target: child.id.rawValue.uuidString, message: "not a peer")
            ))
            #expect(send.receipt?.outcome == .refused)
            #expect(send.receipt?.explanation
                == AgentMessagingReceiptText.refusal(.targetNotFound))
            let skill = try #require(await local.agentMessagingSkillForTesting())
            let childCaptures = Array(recorder.all.dropFirst(capturesBeforeChild))
            #expect(!childCaptures.isEmpty)
            #expect(childCaptures.allSatisfy {
                $0["OPENCODE_CONFIG_CONTENT"]?.contains(skill.path) != true
            })
            let ticket = try await local.conversationServiceTicket(child.id)
            let registry = try #require(await local.openCodeServicesForTesting())
            #expect(await registry.agentMessageTokenForTesting(
                generation: ticket.serviceGeneration) == nil)
        } catch { await host.shutdown(); throw error }
        await host.shutdown()
    }

    @Test func sameHostRecoveryRefusesShellAndKeepsManagedAgentChildIsolation() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5")
        let directoryFixture = try HostDirectoryFixture()
        defer { directoryFixture.remove() }
        let build = try directoryFixture.key()
        let catalogue = try HostServicePaths.managedCatalogueDirectory(
            namespace: directoryFixture.namespace, build: build, base: fixture.root)
        let store = try SessionStore(
            directory: catalogue, managed: true, namespace: directoryFixture.namespace)
        let directory = try directoryFixture.store()
        try await directory.register(directoryFixture.runtime(key: build, hostID: store.hostID))
        try await directory.activate(build, order: directoryFixture.order(),
                                     expectedRevision: 0, explicit: true)
        let paths = try HostServicePaths.managed(
            namespace: directoryFixture.namespace, build: build,
            base: URL(fileURLWithPath: "/private/tmp"))
        let identity = RuntimeBuildIdentity(
            version: "fixture", build: "1",
            hostBuild: HostBuildIdentity(key: build, inputsSchema: 1))
        try makeRecoveryProvider(fixture)
        let root = HarnessSessionID("ses_home")
        let database = try recoveryDatabase(fixture, session: root)
        var launchEnvironment = environment(fixture)
        launchEnvironment["ZDOTDIR"] = fixture.root.path
        launchEnvironment["FAKE_AGENT_PROMPT"] = "accept"
        launchEnvironment["OPENCODE_DB"] = database.path

        let oldGeneration = UUID()
        let oldLocal = try makeLocal(
            fixture, hook: try makeHook(fixture), environment: launchEnvironment,
            agentMessaging: true, generation: oldGeneration)
        let oldPolicy = ManagedHostPolicy(
            directory: directory, build: build,
            reference: .init(hostID: store.hostID, generation: oldGeneration),
            catalogueBase: fixture.root)
        try await oldPolicy.publishExecutingGeneration()
        let launches = EnvironmentRecorder()
        let oldHost = try PersistentTerminalHost(
            local: oldLocal, store: store, generation: oldGeneration, policy: oldPolicy,
            recoveryValidator: { _, _ in },
            agentLaunchAdapter: { spec, id, orchestration in
                guard let orchestration else { throw AgentOrchestrationError.unsupported }
                launches.record(["credential": orchestration.credential])
                return TerminalSession(
                    id: id, title: "Main", workingDirectory: spec.workingDirectory,
                    harness: .claudeCode, process: .running)
            },
            agentControlPerformer: oldLocal.agentControlPerformer(store: store, policy: oldPolicy),
            agentSocketURL: URL(fileURLWithPath: "/tmp/mh-agent-test.sock"),
            agentCredentialGenerator: { "source-parent-credential" })

        var oldServer: HostRPCServer?
        var newLocal: LocalTerminalHost?
        var newHost: PersistentTerminalHost?
        var newServer: HostRPCServer?
        var facade: MultiplexedTerminalHost?
        func cleanup() async {
            await facade?.disconnect()
            if let newServer { _ = await newServer.stopAndJoinForTesting() }
            if let newHost { await newHost.shutdown() }
            else if let newLocal { await newLocal.shutdown() }
            if let oldServer { _ = await oldServer.stopAndJoinForTesting() }
            await oldHost.shutdown()
        }

        do {
            let server = HostRPCServer(host: oldHost, paths: paths, buildIdentity: identity)
            try server.start()
            oldServer = server
            let main = try await oldHost.createAgentMain(
                .init(workingDirectory: fixture.root.path), operationID: UUID())
            let mainID = try #require(main.recordID)
            let sourceCredential = try #require(launches.last?["credential"])
            let reply = try await oldHost.agentCommand(
                .spawn(directory: fixture.root.path, task: "First fixture task"),
                credential: sourceCredential, operationID: UUID())
            guard case .spawned(let childID) = reply else { throw FixtureFailure.capture }
            let child = try #require(try store.record(id: childID))
            #expect(try store.agentChildMain(childID) == mainID)
            #expect(child.terminal.surface == .conversation)
            #expect(child.terminal.openCodeConversationTabs == [root])
            #expect(child.terminal.openCodeConversationSelected == root)
            let oldTerminalID = child.terminal.id
            let rootCreatesBeforeRecovery = try fixture.events()
                .filter { $0 == "interrupt:/api/session" }.count
            #expect(rootCreatesBeforeRecovery == 1)

            // Simulate the source Host generation disappearing. The same
            // managed store and directory runtime keep the record/membership.
            _ = await server.stopAndJoinForTesting()
            oldServer = nil
            await oldHost.shutdown()

            let newGeneration = UUID()
            let newRecorder = EnvironmentRecorder()
            let local = try makeLocal(
                fixture, hook: try makeHook(fixture), environment: launchEnvironment,
                recorder: newRecorder, agentMessaging: true, generation: newGeneration)
            newLocal = local
            let policy = ManagedHostPolicy(
                directory: directory, build: build,
                reference: .init(hostID: store.hostID, generation: newGeneration),
                catalogueBase: fixture.root)
            try await policy.publishExecutingGeneration()
            let host = try PersistentTerminalHost(
                local: local, store: store, generation: newGeneration, policy: policy,
                recoveryValidator: { _, _ in },
                agentLaunchAdapter: { spec, id, _ in
                    TerminalSession(
                        id: id, title: "Main", workingDirectory: spec.workingDirectory,
                        harness: .claudeCode, process: .running)
                },
                agentControlPerformer: local.agentControlPerformer(store: store, policy: policy),
                agentSocketURL: URL(fileURLWithPath: "/tmp/mh-agent-test.sock"),
                agentCredentialGenerator: { "recovered-parent-credential" })
            newHost = host
            // The relaunched parent is represented by its still-bound family
            // record; only its executing generation changed.
            var liveMain = try #require(try store.record(id: mainID))
            liveMain.generation = newGeneration
            liveMain.terminal.process = .running
            liveMain.terminal.retentionReason = nil
            liveMain.revision += 1
            try store.save(liveMain)

            let newServerInstance = HostRPCServer(host: host, paths: paths, buildIdentity: identity)
            try newServerInstance.start()
            newServer = newServerInstance
            let peer = RemoteTerminalHost(
                paths: paths, ensureService: { throw TerminalHostError.notRunning },
                resolveOpenCodeVersion: { _ in "2.2.5" })
            let multiplexed = MultiplexedTerminalHost(
                directory: directory, catalogueBase: fixture.root,
                resolveOpenCodeVersion: { _ in "2.2.5" },
                connect: { _ in peer })
            facade = multiplexed

            let retainedChild = try #require(try store.record(id: childID))
            let retainedRestoration = try #require(try store.conversationRestoration(terminalID: oldTerminalID))
            let retainedFamily = try #require(try store.agentFamily(mainID: mainID))
            let shellOperation = UUID()
            let coordinator = HostRecordUpgradeCoordinator(
                directory: directory, peers: multiplexed, catalogueBase: fixture.root)
            // Exercise the public recovery entry point with an already reviewed
            // choice, not the default conversation picked from the sidebar row.
            let shellReview = try await coordinator.prepareRecovery(
                recordID: childID, restoration: .shell(directory: fixture.root.path),
                operationID: shellOperation)
            try await directory.reserveRecovery(shellReview)
            await #expect(throws: TerminalHostError.launchFailed(HostLifecycleIssue.recoveryUnavailable.rawValue)) {
                _ = try await multiplexed.recover(
                    oldTerminalID, configuration: nil, operationID: shellOperation,
                    target: nil, newConversation: false)
            }
            #expect(try await directory.targetOperation(shellOperation)?.terminalID == nil)
            try #require(try await directory.route(childID) == shellReview.route)
            #expect(try store.record(id: childID) == retainedChild)
            #expect(try store.conversationRestoration(terminalID: oldTerminalID) == retainedRestoration)
            #expect(try store.agentChildMain(childID) == mainID)
            #expect(try store.agentFamily(mainID: mainID) == retainedFamily)
            #expect(await local.sessions().isEmpty)

            let capturesBeforeRecovery = newRecorder.all.count
            let recovered = try await multiplexed.recover(
                oldTerminalID, configuration: nil, operationID: UUID(),
                target: nil, newConversation: false)
            #expect(recovered.recordID == childID)
            #expect(recovered.id != oldTerminalID)
            #expect(recovered.process.isLive)
            #expect(recovered.openCodeConversationTabs == [root])
            #expect(recovered.openCodeConversationSelected == root)
            #expect(try store.agentChildMain(childID) == mainID)
            #expect(try fixture.events()
                .filter { $0 == "interrupt:/api/session" }.count == rootCreatesBeforeRecovery)

            let skill = try #require(await local.agentMessagingSkillForTesting())
            let recoveryCaptures = Array(newRecorder.all.dropFirst(capturesBeforeRecovery))
            #expect(!recoveryCaptures.isEmpty)
            #expect(recoveryCaptures.allSatisfy {
                $0["OPENCODE_CONFIG_CONTENT"]?.contains(skill.path) != true
            })
            let recoveredTicket = try await local.conversationServiceTicket(recovered.id)
            let registry = try #require(await local.openCodeServicesForTesting())
            #expect(await registry.agentMessageTokenForTesting(
                generation: recoveredTicket.serviceGeneration) == nil)

            // The retained parent family still lists and addresses the child.
            let listed = try await host.agentCommand(
                .list, credential: "recovered-parent-credential", operationID: UUID())
            guard case .children(let members) = listed, members.count == 1 else {
                throw FixtureFailure.capture
            }
            #expect(members[0].childID == childID)
            #expect(members[0].isActive)
            let sent = try await host.agentCommand(
                .send(child: childID, text: "First fixture task"),
                credential: "recovered-parent-credential", operationID: UUID())
            #expect(sent == .accepted)
            #expect(try fixture.events().filter { $0 == "agent-prompt:correct" }.count == 2)
            let reader = try #require(await registry.generationEvents(recoveredTicket))
            #expect(await reader.boundRoot(recoveredTicket)?.session == root)

            // Peer messaging keeps the same isolation after recovery.
            let sender = try await local.create(.init(
                executable: "/bin/sh", arguments: ["-c", "exec /bin/sleep 30"],
                environment: ["ENV": "", "BASH_ENV": ""],
                workingDirectory: fixture.root.path, title: "Peer", harness: .shell))
            let senderToken = try #require(await local.agentMessagingToken(for: sender.id))
            let senderIdentity = AgentMessagingIdentity.terminal(
                id: sender.id.rawValue.uuidString, credential: senderToken)
            let recoveredCatalogue = await local.agentMessagingCatalogue(sender: sender.id)
            #expect(!recoveredCatalogue.contains { $0.terminalID == recovered.id })
            let refused = await local.agentMessagingRespond(to: .init(
                identity: senderIdentity,
                operation: .send(target: recovered.id.rawValue.uuidString, message: "not a peer")))
            #expect(refused.receipt?.outcome == .refused)

            // An ordinary conversation created after the restart keeps the
            // existing peer launch: skill, messaging credential and discovery.
            let ordinaryCapturesBefore = newRecorder.all.count
            let ordinary = try await host.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.root.path))
            let ordinaryCaptures = Array(newRecorder.all.dropFirst(ordinaryCapturesBefore))
            #expect(ordinaryCaptures.contains {
                $0["OPENCODE_CONFIG_CONTENT"]?.contains(skill.path) == true
            })
            let ordinaryTicket = try await local.conversationServiceTicket(ordinary.id)
            #expect(await registry.agentMessageTokenForTesting(
                generation: ordinaryTicket.serviceGeneration) != nil)
            let ordinaryCatalogue = await local.agentMessagingCatalogue(sender: sender.id)
            #expect(ordinaryCatalogue.contains { $0.terminalID == ordinary.id })
            #expect(!ordinaryCatalogue.contains { $0.terminalID == recovered.id })
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    @Test(arguments: [false, true])
    func managedAcknowledgementRepairsUnknownDirectoryWithoutReacquiring(afterRestart: Bool) async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let directoryFixture = try HostDirectoryFixture()
        defer { directoryFixture.remove() }
        let store = try SessionStore(directory: fixture.root.appendingPathComponent("ack-gap"),
            managed: true, namespace: directoryFixture.namespace)
        let (directory, runtime) = try await directoryFixture.activeStore(hostID: store.hostID)
        let originalGeneration = UUID()
        let originalLocal = try makeLocal(fixture, generation: originalGeneration)
        let original = HostReference(hostID: store.hostID, generation: originalGeneration)
        let originalPolicy = ManagedHostPolicy(directory: directory, build: runtime.key, reference: original)
        try await originalPolicy.publishExecutingGeneration()
        let operationID = UUID(), recordID = SessionRecordID(), terminalID = TerminalSessionID()
        let request = OpenCodeConversationRequest(workingDirectory: fixture.root.path)
        _ = try store.beginConversationCreate(id: operationID, recordID: recordID, terminalID: terminalID, request: request)
        _ = try await originalPolicy.reserveCreate(recordID: recordID, terminalID: terminalID,
                                                   operationID: operationID, surface: .conversation)
        _ = try store.admitConversationCreateStart(id: operationID, request: request)
        try await originalPolicy.recordUnknown(operationID: operationID)
        let created = try await originalLocal.createConversation(request, id: terminalID)
        var launch = try #require(await originalLocal.openCodeLaunchContext(terminalID))
        launch.bridgeID = nil
        let restoration = try HostConversationRestoration(launch: launch, configuration: request.configuration,
            tabs: created.openCodeConversationTabs ?? [], selected: created.openCodeConversationSelected)
        try store.recordConversationCreateStarted(id: operationID, request: request, session: created,
                                                   owner: original, restoration: restoration)
        let local: LocalTerminalHost
        let policy: ManagedHostPolicy
        if afterRestart {
            await originalLocal.shutdown()
            let generation = UUID()
            local = try makeLocal(fixture, generation: generation)
            policy = ManagedHostPolicy(directory: directory, build: runtime.key,
                reference: .init(hostID: store.hostID, generation: generation))
            try await policy.publishExecutingGeneration()
        } else {
            local = originalLocal
            policy = originalPolicy
        }
        let host = try PersistentTerminalHost(local: local, store: store,
            generation: policy.reference.generation, policy: policy)
        // Replay is owner evidence, not a new launch: changing the installed
        // binary must not add a version probe or a second acquisition.
        try Data("#!/bin/sh\nprintf '2.2.7\\n'\n".utf8).write(to: fixture.executable)
        do {
            if afterRestart {
                await #expect(throws: (any Error).self) {
                    _ = try await host.createConversation(request, operationID: operationID)
                }
                #expect(await local.sessions().isEmpty)
                #expect(try store.record(id: recordID) == nil)
            } else {
                let repaired = try await host.createConversation(request, operationID: operationID)
                #expect(repaired.id == terminalID)
                #expect(await local.sessions().count == 1)
            }
            let route = try #require(await directory.route(recordID))
            #expect(route.current == HostedTerminalReference(host: original, terminalID: terminalID))
            #expect(try store.conversationCreateAcknowledgement(id: operationID, request: request) == route.current)
            let allocation = try #require(await directory.allocation(id: operationID))
            #expect(allocation.outcome == .started(route.current))
        } catch { await host.shutdown(); throw error }
        await host.shutdown()
    }

    @Test func reviewACleanRefusalDoesNotConsumeLastAllocationAndAllowsTUI() async throws {
        // Task B #99 admits exact 2.2.7, so this refusal gate uses 2.2.6 (still closed)
        // to exercise the same allocation/TUI path without colliding with the new policy.
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.6")
        let directoryFixture = try HostDirectoryFixture(); defer { directoryFixture.remove() }
        let store = try SessionStore(directory: fixture.root.appendingPathComponent("refusal"),
            managed: true, namespace: directoryFixture.namespace)
        let (directory, runtime) = try await directoryFixture.activeStore(hostID: store.hostID)
        let generation = UUID()
        let recorder = EnvironmentRecorder()
        let local = try makeLocal(fixture, hook: try makeHook(fixture), recorder: recorder, generation: generation)
        let policy = ManagedHostPolicy(directory: directory, build: runtime.key,
            reference: .init(hostID: store.hostID, generation: generation))
        try await policy.publishExecutingGeneration()
        for _ in 0..<(HostDirectoryStore.maximumLiveAllocations - 1) {
            _ = try await directoryFixture.reserveCreate(store: directory, runtime: runtime)
        }
        let host = try PersistentTerminalHost(local: local, store: store, generation: generation, policy: policy)
        do {
            for _ in 0..<3 {
                let id = UUID()
                await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.unsupportedRuntime.rawValue)) {
                    _ = try await host.createConversation(.init(workingDirectory: fixture.root.path), operationID: id)
                }
                #expect(try store.operation(id: id) == nil)
                #expect(try await directory.allocation(id: id) == nil)
                #expect(await host.pendingInitialPublication.isEmpty)
                #expect(try await directory.capacityCount() == HostDirectoryStore.maximumLiveAllocations - 1)
            }
            #expect(recorder.all.isEmpty)
            #expect(try fixture.events().isEmpty)
            let tui = try await host.create(TerminalLaunchSpec(executable: fixture.executable.path,
                workingDirectory: fixture.root.path, title: "OpenCode", harness: .opencode))
            #expect(tui.surface != .conversation)
            #expect(tui.process.isLive)
        } catch { await close(host); throw error }
        await close(host)
    }

    @Test(arguments: [false, true])
    func reviewANativeHomeObservationPersistsWithoutRevivingSelection(closeLast: Bool) async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let directoryFixture = try HostDirectoryFixture(); defer { directoryFixture.remove() }
        let store = try SessionStore(directory: fixture.root.appendingPathComponent("home-observation"),
            managed: true, namespace: directoryFixture.namespace)
        let (directory, runtime) = try await directoryFixture.activeStore(hostID: store.hostID)
        let generation = UUID(), root = HarnessSessionID("ses_review_home")
        let local = try makeLocal(fixture, generation: generation)
        let policy = ManagedHostPolicy(directory: directory, build: runtime.key,
            reference: .init(hostID: store.hostID, generation: generation))
        try await policy.publishExecutingGeneration()
        let host = try PersistentTerminalHost(local: local, store: store, generation: generation, policy: policy)
        do {
            let created = try await host.createConversation(.init(workingDirectory: fixture.root.path))
            let attachment = try await host.attachConversation(created.id)
            func perform(_ operation: OpenCodeTabOperation) async throws {
                let current = try #require(await local.sessions().first { $0.id == created.id }?.openCodeNativeTabs)
                try await host.performOpenCodeTabOperation(created.id, attachmentID: attachment.id,
                    bridgeID: current.bridgeID, layoutGeneration: current.snapshot.layoutGeneration, operation: operation)
            }
            func waitForNativeTabs(_ tabs: [HarnessSessionID], route: OpenCodeNativeRoute) async throws {
                // Membership/selection persistence can precede the accepted native layout.
                // Wait for that layout before capturing the next mutation's generation.
                try await eventually {
                    guard let current = await local.sessions().first(where: { $0.id == created.id })?.openCodeNativeTabs else {
                        return false
                    }
                    return current.controlsAvailable && current.snapshot.complete
                        && current.snapshot.tabs.map(\.sessionID) == tabs && current.snapshot.route == route
                }
            }
            try await perform(.open(root))
            try await eventually {
                await local.sessions().first { $0.id == created.id }?.openCodeConversationTabs == [root]
            }
            try await waitForNativeTabs([root], route: .home)
            try await perform(.select(root))
            try await eventually { try store.record(terminalID: created.id)?.terminal.openCodeConversationSelected == root }
            try await waitForNativeTabs([root], route: .session(root))
            try await perform(closeLast ? .close(root) : .new)
            try await eventually {
                let saved = try store.record(terminalID: created.id)?.terminal
                return saved?.openCodeConversationSelected == nil
                    && saved?.openCodeConversationTabs == (closeLast ? [] : [root])
            }
            let reopened = try SessionStore(directory: fixture.root.appendingPathComponent("home-observation"), readOnly: true, managed: true,
                namespace: directoryFixture.namespace)
            let restoration = try #require(try reopened.conversationRestoration(terminalID: created.id))
            #expect(restoration.selected == nil)
            #expect(restoration.tabs == (closeLast ? [] : [root]))
            #expect(try reopened.record(terminalID: created.id)?.terminal.retentionWarning == nil)
        } catch { await close(host); throw error }
        await close(host)
    }

    @Test(arguments: [false, true])
    func reviewANativeHomeRecoveryKeepsSurfaceAndRecord(newConversation: Bool) async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let directoryFixture = try HostDirectoryFixture(); defer { directoryFixture.remove() }
        let build = try directoryFixture.key()
        let base = try PrivateRuntimeDirectory.prepare(at: fixture.root.appendingPathComponent("catalogues"))
        let catalogue = try HostServicePaths.managedCatalogueDirectory(namespace: directoryFixture.namespace, build: build, base: base)
        let store = try SessionStore(directory: catalogue, managed: true, namespace: directoryFixture.namespace)
        let directory = try directoryFixture.store()
        let runtime = directoryFixture.runtime(key: build, hostID: store.hostID)
        try await directory.register(runtime)
        try await directory.activate(build, order: directoryFixture.order(), expectedRevision: 0, explicit: true)
        let generation = UUID()
        let local = try makeLocal(fixture, generation: generation)
        let policy = ManagedHostPolicy(directory: directory, build: build,
            reference: .init(hostID: store.hostID, generation: generation), catalogueBase: base)
        try await policy.publishExecutingGeneration()
        let host = try PersistentTerminalHost(local: local, store: store, generation: generation,
            policy: policy, recoveryValidator: { _, _ in })
        let socketBase = try PrivateRuntimeDirectory.prepare(
            at: URL(fileURLWithPath: "/private/tmp/mh-ra-" + UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: socketBase) }
        let paths = try HostServicePaths.managed(namespace: directoryFixture.namespace, build: build, base: socketBase)
        let server = HostRPCServer(host: host, paths: paths, buildIdentity: RuntimeBuildIdentity(
            version: "fixture", build: "1", hostBuild: HostBuildIdentity(key: build, inputsSchema: 1)))
        try server.start()
        let facade = MultiplexedTerminalHost(directory: directory, catalogueBase: base,
            resolveOpenCodeVersion: { _ in "2.2.5" },
            connect: { _ in RemoteTerminalHost(paths: paths, ensureService: { throw TerminalHostError.notRunning }) })
        do {
            let source = try await host.createConversation(.init(workingDirectory: fixture.root.path))
            try await host.terminate(source.id)
            let operationID = UUID()
            let recovered = try await facade.recover(source.id, configuration: nil,
                operationID: operationID, target: nil, newConversation: newConversation)
            #expect(recovered.surface == .conversation)
            #expect(recovered.process.isLive)
            #expect(recovered.id != source.id)
            #expect(recovered.recordID == source.recordID)
            #expect(recovered.openCodeConversationTabs == [])
            #expect(recovered.openCodeConversationSelected == nil)
            let replay = try await facade.recover(source.id, configuration: nil,
                operationID: operationID, target: nil, newConversation: newConversation)
            #expect(replay.id == recovered.id)
        } catch {
            await facade.disconnect(); server.stop(); await close(host); throw error
        }
        await facade.disconnect(); server.stop(); await close(host)
    }

    @Test func managedConversationRefusesForeignServiceGenerationBeforeIntent() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let directoryFixture = try HostDirectoryFixture()
        defer { directoryFixture.remove() }
        let store = try SessionStore(directory: fixture.root.appendingPathComponent("foreign-generation"),
            managed: true, namespace: directoryFixture.namespace)
        let (directory, runtime) = try await directoryFixture.activeStore(hostID: store.hostID)
        let local = try makeLocal(fixture)
        var foreign = UUID()
        while foreign == (try await local.serviceHostGeneration()) { foreign = UUID() }
        let policy = ManagedHostPolicy(directory: directory, build: runtime.key,
            reference: .init(hostID: store.hostID, generation: foreign))
        let host = try PersistentTerminalHost(local: local, store: store, generation: foreign, policy: policy)
        let id = UUID()
        await #expect(throws: HostLifecycleIssue.invalidRuntime) {
            _ = try await host.createConversation(.init(workingDirectory: fixture.root.path), operationID: id)
        }
        #expect(try store.operation(id: id) == nil)
        #expect(try await directory.allocation(id: id) == nil)
        #expect(await local.sessions().isEmpty)
        await host.shutdown()
    }

    @Test func cancelledManagedPublicationStopsAcknowledgedClientWithoutPTYProofOrRespawn() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let directoryFixture = try HostDirectoryFixture(); defer { directoryFixture.remove() }
        let store = try SessionStore(directory: fixture.root.appendingPathComponent("cancel-create"),
            managed: true, namespace: directoryFixture.namespace)
        let (directory, runtime) = try await directoryFixture.activeStore(hostID: store.hostID)
        let generation = UUID()
        let local = try makeLocal(fixture, generation: generation)
        let policy = ManagedHostPolicy(directory: directory, build: runtime.key,
            reference: .init(hostID: store.hostID, generation: generation))
        try await policy.publishExecutingGeneration()
        let host = try PersistentTerminalHost(local: local, store: store, generation: generation, policy: policy)
        let (entered, didEnter) = AsyncStream<Void>.makeStream()
        let (release, resume) = AsyncStream<Void>.makeStream()
        await host.setManagedInitialPublicationBarrierForTesting {
            didEnter.yield(())
            for await _ in release { break }
        }
        let operationID = UUID(), request = OpenCodeConversationRequest(workingDirectory: fixture.root.path)
        let task = Task { try await host.createConversation(request, operationID: operationID) }
        var arrival = entered.makeAsyncIterator()
        _ = await arrival.next()
        task.cancel()
        resume.yield(())
        resume.finish(); didEnter.finish()
        do {
            await #expect(throws: CancellationError.self) { _ = try await task.value }
            let operation = try #require(try store.operation(id: operationID))
            #expect(operation.state == .ended)
            #expect(try await directory.capacityCount() == 0)
            #expect(try await directory.route(operation.recordID) == nil)
            #expect(try !store.hasObservedProcessEnd(recordID: operation.recordID,
                terminalID: operation.terminalID, host: policy.reference))
            await #expect(throws: HostLifecycleIssue.targetOutcomeUnknown) {
                _ = try await host.createConversation(request, operationID: operationID)
            }
            #expect(try fixture.events().filter { $0 == "start" }.count == 1)
        } catch { await host.shutdown(); throw error }
        await host.shutdown()
    }

    @Test func missingAcknowledgementNeverReacquiresAnUnknownCreate() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let directoryFixture = try HostDirectoryFixture()
        defer { directoryFixture.remove() }
        let store = try SessionStore(directory: fixture.root.appendingPathComponent("unknown-create"),
            managed: true, namespace: directoryFixture.namespace)
        let (directory, runtime) = try await directoryFixture.activeStore(hostID: store.hostID)
        let generation = UUID()
        let local = try makeLocal(fixture, generation: generation)
        let policy = ManagedHostPolicy(directory: directory, build: runtime.key,
            reference: .init(hostID: store.hostID, generation: generation))
        try await policy.publishExecutingGeneration()
        let operationID = UUID(), recordID = SessionRecordID(), terminalID = TerminalSessionID()
        let request = OpenCodeConversationRequest(workingDirectory: fixture.root.path)
        _ = try store.beginConversationCreate(id: operationID, recordID: recordID, terminalID: terminalID, request: request)
        _ = try await policy.reserveCreate(recordID: recordID, terminalID: terminalID,
            operationID: operationID, surface: .conversation)
        _ = try store.admitConversationCreateStart(id: operationID, request: request)
        try await policy.recordUnknown(operationID: operationID)
        let host = try PersistentTerminalHost(local: local, store: store, generation: generation, policy: policy)
        for _ in 0..<2 {
            await #expect(throws: HostLifecycleIssue.targetOutcomeUnknown) {
                _ = try await host.createConversation(request, operationID: operationID)
            }
        }
        #expect(await local.sessions().isEmpty)
        #expect(try await directory.route(recordID) == nil)
        #expect(try await directory.capacityCount() == 1)
        #expect(try store.conversationCreateAcknowledgement(id: operationID, request: request) == nil)
        #expect(try fixture.events().filter { $0 == "start" }.isEmpty)
        await host.shutdown()
    }

    @Test func ptyOperationsReturnNotRunning() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let local = try makeLocal(fixture)
        do {
            let session = try await local.createConversation(OpenCodeConversationRequest(workingDirectory: fixture.root.path))
            await #expect(throws: TerminalHostError.notRunning) { try await local.sendInput([65], to: session.id) }
            await #expect(throws: TerminalHostError.notRunning) { _ = try await local.resize(session.id, columns: 80, rows: 24) }
            await #expect(throws: TerminalHostError.notRunning) { _ = try await local.preview(session.id, lines: 3) }
            await #expect(throws: TerminalHostError.notRunning) { _ = try await local.attach(session.id) }
        } catch {
            await close(local)
            throw error
        }
        await close(local)
    }

    @Test func captureFailureThrowsAndLeavesNoRecord() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let local = try makeLocal(fixture, loginShell: "/bin/zsh", loginCapture: { _, _, _ in throw FixtureFailure.capture })
        await #expect(throws: (any Error).self) {
            _ = try await local.createConversation(OpenCodeConversationRequest(workingDirectory: fixture.root.path))
        }
        #expect(await local.sessions().isEmpty)
        await close(local)
    }

    @Test func missingPinnedServiceGenerationRefusesBeforeCreatingALifetime() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let local = try makeLocal(fixture)
        do {
            let request = OpenCodeConversationRequest(
                workingDirectory: fixture.root.path,
                pinnedServiceGeneration: UUID())
            await #expect(throws: TerminalHostError.self) {
                _ = try await local.createConversation(request)
            }
            #expect(await local.sessions().isEmpty)
        } catch {
            await close(local)
            throw error
        }
        await close(local)
    }

    @Test func conversationPinnedToExistingGenerationJoinsThatService() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let local = try makeLocal(fixture)
        do {
            let first = try await local.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.root.path))
            let firstTicket = try await local.conversationServiceTicket(first.id)
            let other = fixture.root.appendingPathComponent("other", isDirectory: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
            let second = try await local.createConversation(OpenCodeConversationRequest(
                workingDirectory: other.path,
                pinnedServiceGeneration: firstTicket.serviceGeneration))
            let secondTicket = try await local.conversationServiceTicket(second.id)
            #expect(secondTicket.serviceGeneration == firstTicket.serviceGeneration)
            #expect(await local.sessions().count == 2)
        } catch {
            await close(local)
            throw error
        }
        await close(local)
    }

    @Test func unsupportedVersionThrowsLaunchIssue() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.1.4")
        let local = try makeLocal(fixture)
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.unsupportedRuntime.rawValue)) {
            _ = try await local.createConversation(OpenCodeConversationRequest(workingDirectory: fixture.root.path))
        }
        #expect(await local.sessions().isEmpty)
        await close(local)
    }

    @Test func endInterruptsExclusiveRoot() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let local = try makeLocal(fixture)
        let firstRoot = HarnessSessionID("ses_first_root")
        let secondRoot = HarnessSessionID("ses_second_root")
        do {
            let first = try await local.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.root.path),
                id: TerminalSessionID(), tabs: [firstRoot], selected: firstRoot
            )
            let second = try await local.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.root.path),
                id: TerminalSessionID(), tabs: [secondRoot], selected: secondRoot
            )
            try await eventually {
                let sessions = await local.sessions()
                return sessions.count == 2 && sessions.allSatisfy { $0.activity?.status.monitoring == .live }
            }
            try await local.terminateForQuit([first.id])
            let events = try fixture.events()
            #expect(events.contains("interrupt:/api/session/ses_first_root/interrupt"))
            #expect(await local.sessions().contains { $0.id == second.id && $0.process.isLive })
        } catch {
            await close(local)
            throw error
        }
        await close(local)
    }

    @Test func detachKeepsSurfaceAndLease() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let local = try makeLocal(fixture)
        do {
            let session = try await local.createConversation(OpenCodeConversationRequest(workingDirectory: fixture.root.path))
            let attachment = try await local.attachConversation(session.id)
            await local.detach(attachment.id)
            let after = try #require(await local.sessions().first { $0.id == session.id })
            #expect(after.process == .running)
            #expect(after.surface == .conversation)
            let reattached = try await local.attachConversation(session.id)
            #expect(reattached.controlling)
        } catch {
            await close(local)
            throw error
        }
        await close(local)
    }

    @Test func conversationTabsUseCurrentBridgeAndLayout() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let local = try makeLocal(fixture)
        let root = HarnessSessionID("ses_tab_root")
        let other = HarnessSessionID("ses_tab_other")
        do {
            let session = try await local.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.root.path),
                id: TerminalSessionID(), tabs: [root, other], selected: root
            )
            let attachment = try await local.attachConversation(session.id)
            try await eventually {
                let current = await local.sessions().first { $0.id == session.id }
                return current?.openCodeNativeTabs?.snapshot.complete == true
            }
            let state = try #require(
                await local.sessions().first { $0.id == session.id }?.openCodeNativeTabs
            )
            try await local.performOpenCodeTabOperation(
                session.id, attachmentID: attachment.id,
                bridgeID: state.bridgeID, layoutGeneration: state.snapshot.layoutGeneration,
                operation: .select(other)
            )
            try await eventually {
                let current = await local.sessions().first { $0.id == session.id }
                return current?.openCodeNativeTabs?.snapshot.tabs.first(where: \.active)?.sessionID == other
            }
            let current = try #require(
                await local.sessions().first { $0.id == session.id }?.openCodeNativeTabs
            )
            do {
                try await local.performOpenCodeTabOperation(
                    session.id, attachmentID: attachment.id,
                    bridgeID: current.bridgeID,
                    layoutGeneration: current.snapshot.layoutGeneration + 1,
                    operation: .select(root)
                )
                Issue.record("A stale layout generation must be refused")
            } catch {
                #expect(error as? TerminalHostError == .openCodeTabs(.staleTarget))
            }
            do {
                try await local.performOpenCodeTabOperation(
                    session.id, attachmentID: UUID(),
                    bridgeID: current.bridgeID, layoutGeneration: current.snapshot.layoutGeneration,
                    operation: .select(root)
                )
                Issue.record("A foreign attachment must be refused")
            } catch {
                #expect(error as? TerminalHostError == .openCodeTabs(.cancelled))
            }
            let unchanged = await local.sessions().first { $0.id == session.id }
            #expect(unchanged?.openCodeNativeTabs?.snapshot.tabs.first(where: \.active)?.sessionID == other)
            #expect(unchanged?.process == .running)
        } catch {
            await close(local)
            throw error
        }
        await close(local)
    }

    @Test func tabsPersistAndDecode() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let (host, store, _) = try makePersistent(fixture)
        let root = HarnessSessionID("ses_tab_root")
        var terminal = TerminalSession(
            title: "OpenCode", workingDirectory: fixture.root.path, harness: .opencode,
            process: .exited(code: nil), surface: .conversation,
            openCodeConversationTabs: [root], openCodeConversationSelected: root
        )
        terminal.openCodeConversationTabs = [root]
        terminal.openCodeConversationSelected = root
        let record = RetainedSession(generation: host.generation, terminal: terminal)
        try await host.persist(record)
        let saved = try #require(try store.record(terminalID: terminal.id))
        #expect(saved.terminal.openCodeConversationTabs == [root])
        #expect(saved.terminal.openCodeConversationSelected == root)
        let decoded = try JSONDecoder().decode(
            TerminalSession.self, from: JSONEncoder().encode(saved.terminal)
        )
        #expect(decoded.openCodeConversationTabs == [root])
        #expect(decoded.openCodeConversationSelected == root)
        await host.shutdown()
    }

    @Test func hostRestartMarksInterrupted() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let store = try makeStore(fixture)
        let root = HarnessSessionID("ses_restart_root")
        let status = TerminalStatus(agent: .working, monitoring: .live)
        let terminal = TerminalSession(
            title: "OpenCode", workingDirectory: fixture.root.path, harness: .opencode,
            activity: HarnessActivity(harness: .opencode, capabilities: [], status: status, ended: false),
            process: .running, surface: .conversation,
            openCodeConversationTabs: [root], openCodeConversationSelected: root
        )
        try store.save(RetainedSession(generation: UUID(), terminal: terminal))
        let host = try PersistentTerminalHost(local: try makeLocal(fixture), store: store, recoveryValidator: { _, _ in })
        let catalogue = await host.sessions()
        let saved = try #require(catalogue.first { $0.id == terminal.id })
        #expect(saved.process == .interrupted)
        #expect(saved.surface == .conversation)
        #expect(saved.openCodeConversationTabs == [root])
        #expect(saved.openCodeConversationSelected == root)
        #expect(saved.activity?.ended == true)
        #expect(saved.activity?.status.monitoring == .lost)
        await host.shutdown()
    }

    @Test func recoverUsesLastSurfaceWhenSupported() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let store = try makeStore(fixture)
        let root = HarnessSessionID("ses_recover_surface")
        let terminal = try conversationRecord(fixture, root: root, version: "2.2.5")
        try store.save(RetainedSession(generation: UUID(), terminal: terminal))
        let saved = try #require(try store.record(terminalID: terminal.id))
        let local = try makeLocal(fixture, hook: try makeHook(fixture))
        let host = try PersistentTerminalHost(local: local, store: store, recoveryValidator: { _, _ in })
        do {
            let recovered = try await host.recover(saved.terminal.id, configuration: nil, operationID: UUID())
            #expect(recovered.surface == .conversation)
            #expect(recovered.id != saved.terminal.id)
            #expect(recovered.recordID == saved.id)
            #expect(recovered.process == .running)
            #expect(recovered.openCodeConversationTabs == [root])
            #expect(recovered.openCodeConversationSelected == root)
            try await host.terminateForQuit([recovered.id])
        } catch {
            await close(host)
            throw error
        }
        await host.shutdown()
    }

    @Test func recoverUsesTUIWhenVersionNoLongerSupported() async throws {
        // 2.1.4 is outside the conversation allowlist. The recoverable record's real core
        // serves both the managed-resume probe and the TUI, so the fake binary reports a
        // database path and a stable session root; 2.2.5-only native conversations are excluded here.
        let fixture = try OpenCodeServiceFixture.make(version: "2.1.4")
        let database = try sqliteDatabase(fixture, rows: 1)
        let store = try makeStore(fixture)
        let root = HarnessSessionID("ses_recover_tui")
        var terminal = try conversationRecord(fixture, root: root, version: "2.1.4")
        terminal.openCodeResume?.launch.databaseOverride = database.path
        try store.save(RetainedSession(generation: UUID(), terminal: terminal))
        let saved = try #require(try store.record(terminalID: terminal.id))
        let local = try makeLocal(fixture, hook: try makeHook(fixture))
        let host = try PersistentTerminalHost(local: local, store: store, recoveryValidator: { _, _ in })
        do {
            let recovered = try await host.recover(saved.terminal.id, configuration: nil, operationID: UUID())
            #expect(recovered.surface == nil)
            #expect(recovered.harness == .opencode)
            #expect(recovered.process == .running)
            #expect(recovered.id != saved.terminal.id)
            #expect(recovered.recordID == saved.id)
            try await host.terminateForQuit([recovered.id])
        } catch {
            await close(host)
            throw error
        }
        await host.shutdown()
    }

    // MARK: - F1: effective launch environment

    @Test func selectedConfigurationIsAppliedToEveryConversationLaunch() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let configA = try configurationFile(fixture, name: "a")
        let configB = try configurationFile(fixture, name: "b")
        let recorderA = EnvironmentRecorder(), recorderB = EnvironmentRecorder()
        let localA = try makeLocal(fixture, recorder: recorderA)
        let localB = try makeLocal(fixture, recorder: recorderB)
        do {
            _ = try await localA.createConversation(OpenCodeConversationRequest(
                workingDirectory: fixture.root.path,
                configuration: OpenCodeConfigurationReference(name: "A", path: configA.path)
            ))
            _ = try await localB.createConversation(OpenCodeConversationRequest(
                workingDirectory: fixture.root.path,
                configuration: OpenCodeConfigurationReference(name: "B", path: configB.path)
            ))
        } catch {
            await close(localA)
            await close(localB)
            throw error
        }
        // Each selection reaches the actual launched core, never a shared default.
        #expect(recorderA.last?["OPENCODE_CONFIG"] == configA.path)
        #expect(recorderB.last?["OPENCODE_CONFIG"] == configB.path)
        let events = try fixture.events()
        // The service normalizes the configured path through its resolved working
        // directory, so compare the file identity rather than the TMPDIR spelling.
        #expect(events.contains { $0.hasPrefix("opencode-config:") && $0.hasSuffix("a-opencode.json") })
        #expect(events.contains { $0.hasPrefix("opencode-config:") && $0.hasSuffix("b-opencode.json") })
        #expect(!events.contains { $0 == "marker-leak" || $0 == "overlay-leak" })
        await close(localA)
        await close(localB)
    }

    @Test func savedRecoveryAbsenceClearsInheritedStorageSelectors() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let recorder = EnvironmentRecorder()
        var base = environment(fixture)
        base["OPENCODE_DB"] = fixture.root.appendingPathComponent("inherited.db").path
        base["XDG_DATA_HOME"] = fixture.root.appendingPathComponent("inherited-data").path
        base["XDG_CONFIG_HOME"] = fixture.root.appendingPathComponent("inherited-config").path
        base["XDG_STATE_HOME"] = fixture.root.appendingPathComponent("inherited-state").path
        let local = try makeLocal(fixture, environment: base, recorder: recorder)
        let launch = OpenCodeLaunchContext(workingDirectory: fixture.root.path, home: fixture.root.path)
        do {
            _ = try await local.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.root.path),
                id: TerminalSessionID(), tabs: [], selected: nil,
                environment: launch.environment, launchContext: launch
            )
        } catch {
            await close(local)
            throw error
        }
        let effective = try #require(recorder.last)
        // A saved absence stays absent: re-inheriting the Host's values would retarget
        // storage that recovery already validated.
        #expect(effective["OPENCODE_DB"] == nil)
        #expect(effective["XDG_DATA_HOME"] == nil)
        #expect(effective["XDG_CONFIG_HOME"] == nil)
        #expect(effective["XDG_STATE_HOME"] == nil)
        #expect(effective["HOME"] == launch.home)
        let events = try fixture.events()
        #expect(events.contains("opencode-db:"))
        #expect(events.contains("xdg-data:"))
        await close(local)
    }

    // MARK: - F2: native owner-poll keep-awake

    /// #89's final owner poll must include native conversation surfaces, which own
    /// no PTY. A delayed catalogue publication must not drop the assertion while a
    /// native turn is active; ordinary idle state must still release it.
    @Test func nativeConversationWorkAtGraceKeepsAssertionThenReleases() async throws {
        let root = HarnessSessionID("ses_keep_awake_native")
        let fixture = try OpenCodeServiceFixture.make(
            version: "2.2.5", activeSessionID: root.rawValue, sseTurn: true,
            sseTurnHold: true, sseHold: true
        )
        let local = try makeLocal(fixture)
        let spy = KeepAwakeAssertionSpy()
        let controller = KeepAwakeController(
            assertions: spy, sessions: { await local.ownedSessionSnapshots() },
            reason: "synthetic-test"
        )
        defer { controller.shutdown() }
        do {
            let session = try await local.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.root.path),
                id: TerminalSessionID(), tabs: [root], selected: root
            )
            // Hold the SSE turn before the authenticated subscription can establish
            // authority; the hydration read then proves the active root independently.
            fixture.releaseSSE()
            try await eventually {
                let owned = await local.ownedSessionSnapshots()
                return owned.contains { ownedSession in
                    guard ownedSession.id == session.id else { return false }
                    if case .working = StatusLabel.label(for: ownedSession) { return true }
                    return false
                }
            }
            let start = ContinuousClock.now
            controller.update(sessions: await local.ownedSessionSnapshots(), at: start)
            #expect(spy.acquisitions == 1)
            #expect(spy.releases == 0)

            // The coalesced catalogue can still say completed while the native turn
            // is active; the final owner poll must read the router, not that snapshot.
            let stale = TerminalSession(
                title: "stale", workingDirectory: fixture.root.path, harness: .opencode,
                activity: HarnessActivity(
                    harness: .opencode, capabilities: [.started],
                    status: TerminalStatus(agent: .completed, monitoring: .live), ended: false
                ),
                process: .running
            )
            controller.update(sessions: [stale], at: start)
            await controller.tick(at: start + KeepAwakeController.graceInterval)
            #expect(spy.releases == 0, "native-only work at grace expiry must keep the assertion")
            #expect(spy.acquisitions == 1)

            fixture.releaseTurn()
            let idleAt = ContinuousClock.now
            try await eventually {
                let owned = await local.ownedSessionSnapshots()
                return owned.allSatisfy { ownedSession in
                    if case .working = StatusLabel.label(for: ownedSession) { return false }
                    if case .retrying = StatusLabel.label(for: ownedSession) { return false }
                    return true
                }
            }
            controller.update(sessions: await local.ownedSessionSnapshots(), at: idleAt)
            await controller.tick(at: idleAt + KeepAwakeController.graceInterval)
            #expect(spy.releases == 1, "idle native work must release after the grace interval")
            #expect(spy.acquisitions == 1)
        } catch {
            fixture.releaseSSE()
            fixture.releaseTurn()
            await close(local)
            throw error
        }
        await close(local)
    }

    @Test func quietSurfacesKeepValidatedFreshnessAcrossTheRouterWindow() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let local = try makeLocal(fixture)
        let firstRoot = HarnessSessionID("ses_quiet_first")
        let secondRoot = HarnessSessionID("ses_quiet_second")
        do {
            let first = try await local.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.root.path),
                id: TerminalSessionID(), tabs: [firstRoot], selected: firstRoot
            )
            let second = try await local.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.root.path),
                id: TerminalSessionID(), tabs: [secondRoot], selected: secondRoot
            )
            try await eventually {
                let sessions = await local.sessions()
                return sessions.count == 2 && sessions.allSatisfy { $0.activity?.status.monitoring == .live }
            }
            // Both surfaces stay quiet well past the router's 15 s freshness window.
            try await Task.sleep(for: .seconds(17))
            try await local.terminateForQuit([first.id])
            let events = try fixture.events()
            #expect(events.contains("interrupt:/api/session/ses_quiet_first/interrupt"))
            #expect(!events.contains("interrupt:/api/session/ses_quiet_second/interrupt"))
            #expect(await local.sessions().contains { $0.id == second.id && $0.process.isLive })
        } catch {
            await close(local)
            throw error
        }
        await close(local)
    }

    // MARK: - F3: permanent client loss

    @Test func lostCoreStopsSurfaceReleasesLeaseAndLeavesRecoverableRecord() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "lose-after-start", version: "2.2.5", sseHold: true)
        let local = try makeLocal(fixture)
        let root = HarnessSessionID("ses_loss_root")
        do {
            let session = try await local.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.root.path),
                id: TerminalSessionID(), tabs: [root], selected: root
            )
            fixture.releaseSSE()
            try await eventually {
                let record = await local.sessions().first { $0.id == session.id }
                return record?.process.isLive == false
            }
            let record = try #require(await local.sessions().first { $0.id == session.id })
            #expect(record.surface == .conversation)
            #expect(record.process == .interrupted)
            #expect(record.activity?.ended == true)
            #expect(record.activity?.status.monitoring == .lost)
            // The durable identity remains intact so a later recovery can restore it.
            #expect(record.openCodeResume?.sessionID == root)
            // Release, not End: a lost core has no proven exclusive root to interrupt.
            #expect(try !fixture.events().contains { $0.hasPrefix("interrupt:") })
            await #expect(throws: TerminalHostError.notRunning) {
                _ = try await local.attachConversation(session.id)
            }
        } catch {
            await close(local)
            throw error
        }
        await close(local)
    }

    // MARK: - F4: explicit recovery target

    @Test func explicitRecoveryTargetIsIncludedAndSelectedForStableStorage() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let store = try makeStore(fixture)
        let old = HarnessSessionID("ses_recovery_old")
        let target = HarnessSessionID("ses_recovery_confirm")
        let terminal = try conversationRecord(fixture, root: old, version: "2.2.5")
        try store.save(RetainedSession(generation: UUID(), terminal: terminal))
        let saved = try #require(try store.record(terminalID: terminal.id))
        let local = try makeLocal(fixture, hook: try makeHook(fixture))
        let host = try PersistentTerminalHost(local: local, store: store, recoveryValidator: { _, _ in })
        do {
            let explicit = explicitTarget(saved.terminal, sessionID: target)
            let recovered = try await host.recover(
                saved.terminal.id, configuration: nil, operationID: UUID(), target: explicit
            )
            #expect(recovered.surface == .conversation)
            #expect(recovered.openCodeConversationSelected == target)
            #expect(recovered.openCodeConversationTabs?.contains(target) == true)
            #expect(recovered.openCodeConversationTabs?.contains(old) == true)
            // The running client and the persisted resume identity agree.
            #expect(recovered.openCodeResume?.sessionID == target)
            try await host.terminateForQuit([recovered.id])
        } catch {
            await close(host)
            throw error
        }
        await host.shutdown()
    }

    @Test func explicitRecoveryTargetExcludesOldTabsWhenStorageChanged() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let store = try makeStore(fixture)
        let old = HarnessSessionID("ses_recovery_old")
        let target = HarnessSessionID("ses_recovery_confirm")
        let terminal = try conversationRecord(fixture, root: old, version: "2.2.5")
        try store.save(RetainedSession(generation: UUID(), terminal: terminal))
        let saved = try #require(try store.record(terminalID: terminal.id))
        let local = try makeLocal(fixture, hook: try makeHook(fixture))
        let host = try PersistentTerminalHost(local: local, store: store, recoveryValidator: { _, _ in })
        do {
            var explicit = explicitTarget(saved.terminal, sessionID: target)
            explicit.launch.dataHome = fixture.root.appendingPathComponent("different-data").path
            let recovered = try await host.recover(
                saved.terminal.id, configuration: nil, operationID: UUID(), target: explicit
            )
            #expect(recovered.surface == .conversation)
            #expect(recovered.openCodeConversationSelected == target)
            // A changed storage location must not retarget the old session IDs.
            #expect(recovered.openCodeConversationTabs == [target])
            #expect(recovered.openCodeResume?.sessionID == target)
            try await host.terminateForQuit([recovered.id])
        } catch {
            await close(host)
            throw error
        }
        await host.shutdown()
    }

    // MARK: - F5: cancellation fences

    @Test func cancellationDuringOptionLoadingDoesNotPublishRunningRecord() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "slow-options", version: "2.2.5")
        let local = try makeLocal(fixture)
        let directory = fixture.root.path
        let task = Task {
            try await local.createConversation(OpenCodeConversationRequest(workingDirectory: directory))
        }
        do {
            try await eventually { try fixture.events().contains("agent-get") }
        } catch {
            task.cancel()
            _ = await task.result
            await close(local)
            throw error
        }
        task.cancel()
        await #expect(throws: (any Error).self) { _ = try await task.value }
        #expect(await local.sessions().isEmpty)
        #expect(try !fixture.events().contains { $0.hasPrefix("interrupt:") })
        await close(local)
    }

    @Test func persistentCancelledCreateLeavesNoRecordOrLease() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "slow-options", version: "2.2.5")
        let (host, store, _) = try makePersistent(fixture)
        let directory = fixture.root.path
        let task = Task {
            try await host.createConversation(OpenCodeConversationRequest(workingDirectory: directory))
        }
        do {
            try await eventually { try fixture.events().contains("agent-get") }
        } catch {
            task.cancel()
            _ = await task.result
            await host.shutdown()
            throw error
        }
        task.cancel()
        await #expect(throws: (any Error).self) { _ = try await task.value }
        #expect(await host.sessions().isEmpty)
        #expect(try store.page().isEmpty)
        #expect(try !fixture.events().contains { $0.hasPrefix("interrupt:") })
        await host.shutdown()
    }

    // MARK: - P1: provisional startup loss

    @Test func startupLossDuringHomeOptionsDoesNotPublishRunningRecord() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "gated-options", version: "2.2.5")
        let local = try makeLocal(fixture)
        let id = TerminalSessionID()
        let directory = fixture.root.path
        let task = Task {
            try await local.createConversation(
                OpenCodeConversationRequest(workingDirectory: directory),
                id: id, tabs: [], selected: nil
            )
        }
        do {
            try await eventually { try fixture.events().contains("options-gated") }
            try await eventually { try fixture.events().contains("info-fail") }
            // Release drained the lost provisional lease; startup is still parked in
            // the presentation-only HOME option read.
            try await eventually { try fixture.events().contains("eof") }
        } catch {
            task.cancel()
            _ = await task.result
            await close(local)
            throw error
        }
        await #expect(throws: (any Error).self) { _ = try await task.value }
        #expect(await local.sessions().isEmpty)
        await #expect(throws: TerminalHostError.notRunning) {
            _ = try await local.attachConversation(id)
        }
        #expect(try !fixture.events().contains { $0.hasPrefix("interrupt:") })
        await close(local)
    }

    @Test func persistentStartupLossLeavesNoDurableRecord() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "gated-options", version: "2.2.5")
        let (host, store, _) = try makePersistent(fixture)
        let directory = fixture.root.path
        let task = Task {
            try await host.createConversation(
                OpenCodeConversationRequest(workingDirectory: directory)
            )
        }
        do {
            try await eventually { try fixture.events().contains("options-gated") }
            try await eventually { try fixture.events().contains("info-fail") }
            try await eventually { try fixture.events().contains("eof") }
        } catch {
            task.cancel()
            _ = await task.result
            await host.shutdown()
            throw error
        }
        await #expect(throws: (any Error).self) { _ = try await task.value }
        #expect(await host.sessions().isEmpty)
        #expect(try store.page().isEmpty)
        #expect(try !fixture.events().contains { $0.hasPrefix("interrupt:") })
        await host.shutdown()
    }

    @Test func discardReleasesProvisionalSurfaceWithoutEndingRoots() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let local = try makeLocal(fixture)
        let root = HarnessSessionID("ses_discard_root")
        do {
            let session = try await local.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.root.path),
                id: TerminalSessionID(), tabs: [root], selected: root
            )
            _ = await local.discardConversation(session.id)
            #expect(await local.sessions().isEmpty)
            #expect(try !fixture.events().contains { $0.hasPrefix("interrupt:") })
        } catch {
            await close(local)
            throw error
        }
        await close(local)
    }

    @Test func olderCatalogueRecordStillLoads() throws {
        let root = HarnessSessionID("ses_old_root")
        let terminal = TerminalSession(
            title: "OpenCode", workingDirectory: "/tmp", harness: .opencode,
            process: .exited(code: nil), surface: .conversation,
            openCodeConversationTabs: [root], openCodeConversationSelected: root
        )
        let record = RetainedSession(generation: UUID(), terminal: terminal)
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        var terminalObject = try #require(object["terminal"] as? [String: Any])
        terminalObject.removeValue(forKey: "surface")
        terminalObject.removeValue(forKey: "openCodeConversationTabs")
        terminalObject.removeValue(forKey: "openCodeConversationSelected")
        object["terminal"] = terminalObject
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(RetainedSession.self, from: data)
        #expect(decoded.terminal.surface == nil)
        #expect(decoded.terminal.openCodeConversationTabs == nil)
        #expect(decoded.terminal.openCodeConversationSelected == nil)
    }

    private func configurationFile(_ fixture: OpenCodeServiceFixture, name: String) throws -> URL {
        let url = fixture.root.appendingPathComponent("\(name)-opencode.json")
        try Data("{}".utf8).write(to: url)
        return url
    }

    /// A user-confirmed recovery target that keeps the record's saved launch storage.
    private func explicitTarget(_ terminal: TerminalSession, sessionID: HarnessSessionID) -> OpenCodeResumeContext {
        var resume = terminal.openCodeResume ?? OpenCodeResumeContext(
            sessionID: sessionID,
            launch: OpenCodeLaunchContext(workingDirectory: terminal.workingDirectory, home: "/tmp"),
            evidence: .explicitSelection
        )
        resume.sessionID = sessionID
        resume.evidence = .explicitSelection
        return resume
    }

    private func conversationRecord(
        _ fixture: OpenCodeServiceFixture,
        root: HarnessSessionID,
        version: String
    ) throws -> TerminalSession {
        var launch = OpenCodeLaunchContext(
            workingDirectory: fixture.root.path,
            home: fixture.environment["HOME"] ?? fixture.root.path
        )
        launch.profile = .v2_1_4
        launch.reportedVersion = version
        let resume = OpenCodeResumeContext(
            sessionID: root, launch: launch, evidence: .explicitSelection
        )
        let terminal = TerminalSession(
            title: "OpenCode", workingDirectory: fixture.root.path, harness: .opencode,
            process: .exited(code: nil), openCodeResume: resume, surface: .conversation,
            openCodeConversationTabs: [root], openCodeConversationSelected: root
        )
        return terminal
    }

    /// The Host-side recovery probe resolves OpenCode through the account login
    /// shell, outside the fixture's Local environment. A private wrapper keeps
    /// that probe on the same fixture version and storage without touching the
    /// user's PATH. The account shell differs between a local Mac and the
    /// hosted runner, so the provider startup must cover every shell the fixture
    /// can select; a zsh-only `.zshenv` hides it from a bash account shell.
    private func makeRecoveryProvider(_ fixture: OpenCodeServiceFixture) throws {
        let bin = fixture.root.appendingPathComponent("recovery-bin")
        try FileManager.default.createDirectory(
            at: bin, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let executable = bin.appendingPathComponent("opencode")
        let source = """
        #!/bin/sh
        if [ "$#" = 1 ] && [ "$1" = "--version" ]; then printf '2.2.5\\n'; exit 0; fi
        if [ "$1" = "debug" ] && [ "$2" = "paths" ] && [ "$3" = "db" ]; then
            printf '%s\\n' "$OPENCODE_DB"
            exit 0
        fi
        exec "\(fixture.executable.path)" "$@"
        """
        try Data(source.utf8).write(to: executable)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try installLoginShellStartup(
            "export PATH=\"\(bin.path):$PATH\"\n", in: fixture.root)
    }

    /// A real SQLite session row for the same-Host child recovery preflight.
    private func recoveryDatabase(_ fixture: OpenCodeServiceFixture,
                                  session: HarnessSessionID) throws -> URL {
        let url = fixture.root.appendingPathComponent("same-host-recovery.db")
        var database: OpaquePointer?
        #expect(sqlite3_open(url.path, &database) == SQLITE_OK)
        defer { sqlite3_close(database) }
        let sql = "CREATE TABLE session_v2(id TEXT PRIMARY KEY,parent_id TEXT,project_id TEXT,directory TEXT);"
        #expect(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
        var statement: OpaquePointer?
        #expect(sqlite3_prepare_v2(
            database, "INSERT INTO session_v2 VALUES(?,NULL,'project',?)", -1, &statement, nil
        ) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        #expect(sqlite3_bind_text(statement, 1, session.rawValue, -1,
            unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK)
        #expect(sqlite3_bind_text(statement, 2, fixture.root.path, -1,
            unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK)
        #expect(sqlite3_step(statement) == SQLITE_DONE)
        return url
    }

    /// A real SQLite session table for the fixture's fake `opencode debug paths db` probe.
    /// `rows` is the session_v2 count; the saved root is the single row.
    private func sqliteDatabase(_ fixture: OpenCodeServiceFixture, rows: Int) throws -> URL {
        let url = fixture.root.appendingPathComponent("history.db")
        var database: OpaquePointer?
        #expect(sqlite3_open(url.path, &database) == SQLITE_OK)
        defer { sqlite3_close(database) }
        let sql = "CREATE TABLE session_v2(id TEXT PRIMARY KEY,parent_id TEXT,project_id TEXT,directory TEXT);"
        #expect(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
        for _ in 0..<rows {
            let statement = "INSERT INTO session_v2 VALUES(?,NULL,'project','\(fixture.root.path)')"
            var dbStatement: OpaquePointer?
            #expect(sqlite3_prepare_v2(database, statement, -1, &dbStatement, nil) == SQLITE_OK)
            defer { sqlite3_finalize(dbStatement) }
            #expect(sqlite3_bind_text(dbStatement, 1, "ses_recover_tui", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK)
            #expect(sqlite3_step(dbStatement) == SQLITE_DONE)
        }
        return url
    }

    /// A minimal stand-in for `muxhaven-hook`: it discards the v3 mode marker and
    /// bridge ID, then execs the verified executable and saved arguments.
    private func makeHook(_ fixture: OpenCodeServiceFixture) throws -> URL {
        let hook = fixture.root.appendingPathComponent("hook")
        let source = #"""
        #!/bin/sh
        while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do shift; done
        [ "$#" -gt 0 ] && shift
        exec "$@"
        """#
        try Data(source.utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        return hook
    }
}
#endif
