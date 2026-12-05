#if canImport(Darwin)
import Foundation
import CSQLite
import Testing
import MuxHavenCore
@testable import MuxHavenHost

struct SessionStoreTests {
    @Test func conversationAcknowledgementSurvivesCrashGapWithOriginalOwnerAndNoSecondAdmission() throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let id = UUID(), recordID = SessionRecordID(), terminalID = TerminalSessionID(), generation = UUID()
        let request = OpenCodeConversationRequest(workingDirectory: "/tmp/project")
        let hostID: UUID
        do {
            let store = try SessionStore(directory: url, managed: true)
            try store.claimNamespace(HostDeploymentNamespace.production)
            hostID = store.hostID
            _ = try store.beginConversationCreate(id: id, recordID: recordID, terminalID: terminalID, request: request)
            #expect(try store.conversationCreateAcknowledgement(id: id, request: request) == nil)
            guard case .execute = try store.admitConversationCreateStart(id: id, request: request) else {
                Issue.record("First start must be admitted"); return
            }
            #expect(try store.conversationCreateAcknowledgement(id: id, request: request) == nil)
            var launch = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home")
            launch.profile = .v2_1_4; launch.reportedVersion = "2.2.5"
            let context = try HostConversationRestoration(launch: launch,
                configuration: nil, tabs: [], selected: nil)
            let session = TerminalSession(id: terminalID, title: "Home", workingDirectory: "/tmp/project",
                harness: .opencode, process: .running, recordID: recordID, surface: .conversation,
                openCodeConversationTabs: [])
            try store.recordConversationCreateStarted(id: id, request: request, session: session,
                owner: .init(hostID: hostID, generation: generation), restoration: context)
            // No directory-start acknowledgement, route or retained record was published.
            #expect(try store.record(id: recordID) == nil)
        }
        let reopened = try SessionStore(directory: url, managed: true, namespace: HostDeploymentNamespace.production)
        #expect(try reopened.conversationCreateAcknowledgement(id: id, request: request)
            == HostedTerminalReference(host: .init(hostID: hostID, generation: generation), terminalID: terminalID))
        #expect(try reopened.record(id: recordID) == nil, "Reading history must not publish a live record")
        guard case .retained(let operation) = try reopened.admitConversationCreateStart(id: id, request: request) else {
            Issue.record("An acknowledged start must never acquire twice"); return
        }
        #expect(operation.recordID == recordID && operation.terminalID == terminalID && operation.state == .started)
        #expect(throws: SessionStoreError.invalidRecord) {
            try reopened.conversationCreateAcknowledgement(id: id, request: .init(workingDirectory: "/tmp/changed"))
        }
    }

    @Test(arguments: ["generation", "generation_nul", "noncanonical_generation", "record_id", "restoration", "terminal_id", "operation_record", "session"])
    func conversationAcknowledgementRejectsMalformedOrCrossOwnedRows(field: String) throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let store = try SessionStore(directory: url, managed: true)
        let id = UUID(), recordID = SessionRecordID(), terminalID = TerminalSessionID()
        let request = OpenCodeConversationRequest(workingDirectory: "/tmp/project")
        _ = try store.beginConversationCreate(id: id, recordID: recordID, terminalID: terminalID, request: request)
        _ = try store.admitConversationCreateStart(id: id, request: request)
        var launch = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home")
        launch.profile = .v2_1_4; launch.reportedVersion = "2.2.5"
        let context = try HostConversationRestoration(launch: launch,
            configuration: nil, tabs: [], selected: nil)
        let session = TerminalSession(id: terminalID, title: "Home", workingDirectory: "/tmp/project",
            harness: .opencode, process: .running, recordID: recordID, surface: .conversation,
            openCodeConversationTabs: [])
        try store.recordConversationCreateStarted(id: id, request: request, session: session,
            owner: .init(hostID: store.hostID, generation: try #require(UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"))), restoration: context)
        switch field {
        case "generation": try store.execute("UPDATE conversation_contexts SET generation = 'not-a-uuid'")
        case "generation_nul": try store.execute("UPDATE conversation_contexts SET generation = generation || char(0) || 'suffix'")
        case "noncanonical_generation": try store.execute("UPDATE conversation_contexts SET generation = lower(generation)")
        case "record_id": try store.execute("UPDATE conversation_contexts SET record_id = ?", [.text(UUID().uuidString)])
        case "restoration": try store.execute("UPDATE conversation_contexts SET restoration = ?", [.data(Data("{}".utf8))])
        case "terminal_id": try store.execute("UPDATE conversation_contexts SET terminal_id = ?", [.text(UUID().uuidString)])
        case "operation_record": try store.execute("UPDATE catalogue_operations SET record_id = ?", [.text(UUID().uuidString)])
        default: try store.execute("UPDATE catalogue_operations SET session = ?", [.data(try JSONEncoder().encode(
            TerminalSession(title: "Foreign", workingDirectory: "/tmp/project", harness: .opencode, surface: .conversation)))])
        }
        #expect(throws: SessionStoreError.invalidRecord) { try store.conversationCreateAcknowledgement(id: id, request: request) }
    }

    @Test func conversationAcknowledgementRejectsUnmanagedCatalogue() throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let store = try SessionStore(directory: url)
        #expect(throws: SessionStoreError.incompatibleSchema) {
            try store.conversationCreateAcknowledgement(id: UUID(), request: .init(workingDirectory: "/tmp/project"))
        }
    }

    @Test func replacementPublicationRepairsDirectoryGapExactlyOnceAndRejectsOldSourceWrites() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let store = try SessionStore(directory: url, managed: true)
        try store.claimNamespace(HostDeploymentNamespace.production)
        let f = try HostDirectoryFixture(); defer { f.remove() }
        let (directory, runtime) = try await f.activeStore(hostID: store.hostID)
        let (source, _) = try await f.startedRoute(store: directory, runtime: runtime)
        try await directory.publishExecutingGeneration(source.current.host, build: runtime.key)
        let request = try f.surfaceRequest(route: source, build: runtime.key)
        guard case .openCode(let resume) = request.sourceContext.restoration else { throw SessionStoreError.invalidRecord }
        let terminal = TerminalSession(id: source.current.terminalID, title: "Source", workingDirectory: "/tmp/project",
                                        harness: .opencode, process: .running, metadata: request.sourceContext.metadata,
                                        openCodeResume: resume)
        let original = RetainedSession(id: source.recordID, generation: source.current.host.generation, terminal: terminal)
        try store.save(original)
        let prepared = try f.surfacePrepared(request)
        let target = TerminalSession(id: request.replacementID, title: "Conversation", workingDirectory: "/tmp/project",
                                      harness: .opencode, process: .running, surface: .conversation,
                                      openCodeConversationTabs: [HarnessSessionID("ses_source")],
                                      openCodeConversationSelected: HarnessSessionID("ses_source"))
        try store.beginSurfaceReplacement(request)
        try store.prepareSurfaceReplacement(request, prepared: prepared, session: target)
        try store.prepareSurfaceReplacement(request, prepared: prepared, session: target)
        #expect(try store.recordForRoute(source) == original)
        try await directory.reserveSurfaceReplacement(request)
        try await directory.recordSurfaceReplacementStartIntent(request)
        try await directory.recordSurfaceReplacementPrepared(request, prepared: prepared)
        let next = try await directory.commitSurfaceReplacement(request, sourceContext: request.sourceContext)
        #expect(throws: HostLifecycleIssue.unavailable) { try store.recordForRoute(next) }
        let committed = try #require(try await directory.surfaceReplacement(request.id))
        let second = try SessionStore(directory: url, managed: true, namespace: HostDeploymentNamespace.production)
        let published = try second.publishSurfaceReplacement(committed, currentRoute: next)
        #expect(published.id == original.id && published.terminal.id == target.id)
        #expect(try store.publishSurfaceReplacement(committed, currentRoute: next) == published)
        #expect(try store.recordForRoute(next) == published)
        #expect(try store.count() == 1)
        #expect(try store.scalar("SELECT count(*) FROM attempts") == 2)
        #expect(throws: SessionStoreError.invalidRecord) { try store.save(original) }
        #expect(throws: SessionStoreError.invalidRecord) {
            try store.publishSurfaceReplacement(committed, currentRoute: source)
        }
        #expect(try store.recordForRoute(next) == published)
    }

    @Test func managedConversationCreateRetainsRequestIdentityUnknownOutcomeAndHomeStorage() throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let store = try SessionStore(directory: url, managed: true)
        try store.claimNamespace(HostDeploymentNamespace.production)
        let id = UUID(), recordID = SessionRecordID(), terminalID = TerminalSessionID()
        let request = OpenCodeConversationRequest(workingDirectory: "/tmp/project")
        let intent = try store.beginConversationCreate(id: id, recordID: recordID, terminalID: terminalID, request: request)
        guard case .execute = try store.admitConversationCreateStart(id: id, request: request) else {
            Issue.record("The first exact create must acquire start admission"); return
        }
        let second = try SessionStore(directory: url, managed: true, namespace: HostDeploymentNamespace.production)
        guard case .retained(let retained) = try second.admitConversationCreateStart(id: id, request: request) else {
            Issue.record("An uncertain start must not acquire a second lifetime"); return
        }
        #expect(retained.state == .unknown)
        let retry = try store.beginConversationCreate(id: id, recordID: recordID, terminalID: terminalID, request: request)
        #expect(retry.id == intent.id && retry.state == .unknown)
        #expect(throws: SessionStoreError.invalidRecord) {
            try store.beginConversationCreate(id: id, recordID: recordID, terminalID: terminalID,
                                               request: OpenCodeConversationRequest(workingDirectory: "/tmp/other"))
        }
        var launch = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home")
        launch.profile = .v2_1_4; launch.reportedVersion = "2.2.5"
        let home = try HostConversationRestoration(launch: launch, configuration: nil, tabs: [], selected: nil)
        let terminal = TerminalSession(id: terminalID, title: "Home", workingDirectory: "/tmp/project",
                                        harness: .opencode, process: .running, recordID: recordID,
                                        surface: .conversation, openCodeConversationTabs: [])
        let owner = HostReference(hostID: store.hostID, generation: UUID())
        try store.recordConversationCreateStarted(id: id, request: request, session: terminal, owner: owner, restoration: home)
        let route = HostRecordRoute(recordID: recordID, current: HostedTerminalReference(
            host: owner, terminalID: terminalID), revision: 1)
        #expect(throws: HostLifecycleIssue.unavailable) { try store.recordForRoute(route) }
        let saved = try store.publishConversationCreate(id: id, request: request, currentRoute: route)
        #expect(try store.publishConversationCreate(id: id, request: request, currentRoute: route) == saved)
        #expect(try store.conversationRestoration(terminalID: terminalID) == home)
        #expect(try store.count() == 1)
        var updated = saved
        let configuration = OpenCodeConfigurationReference(name: "Reviewed", path: "/tmp/reviewed.json")
        updated.terminal.openCodeConfiguration = configuration
        launch.dataHome = "/tmp/other-storage"
        let reviewed = try HostConversationRestoration(launch: launch, configuration: configuration, tabs: [], selected: nil)
        try store.saveConversation(updated, restoration: reviewed)
        #expect(try store.upgradeContextRevision(recordID: recordID) == 1)
        #expect(try store.conversationRestoration(terminalID: terminalID) == reviewed)
        updated.terminal.openCodeConfiguration = nil
        let cleared = try HostConversationRestoration(launch: launch, configuration: nil, tabs: [], selected: nil)
        try store.saveConversation(updated, restoration: cleared)
        #expect(try store.upgradeContextRevision(recordID: recordID) == 2)
        #expect(try store.conversationRestoration(terminalID: terminalID)?.configuration == nil)
    }

    @Test func surfaceFingerprintsBindDraftAndSelectionWithoutPersistingDraft() throws {
        var launch = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home")
        launch.profile = .v2_1_4; launch.reportedVersion = "2.2.5"
        let a = HarnessSessionID("ses_a"), b = HarnessSessionID("ses_b")
        let first = HostRestoration.openCodeConversation(try HostConversationRestoration(
            launch: launch, configuration: nil, tabs: [a, b], selected: a))
        let second = HostRestoration.openCodeConversation(try HostConversationRestoration(
            launch: launch, configuration: nil, tabs: [a, b], selected: b))
        let id = UUID()
        let fingerprint = try SessionStore.surfaceRequestFingerprint(operationID: id, destination: .tui,
                                                                     restoration: first, draft: "private draft")
        #expect(fingerprint.utf8.count == 64 && !fingerprint.contains("private draft"))
        #expect(try SessionStore.surfaceRequestFingerprint(operationID: id, destination: .tui,
                                                           restoration: first, draft: "changed draft") != fingerprint)
        #expect(try SessionStore.surfaceRequestFingerprint(operationID: id, destination: .tui,
                                                           restoration: second, draft: "private draft") != fingerprint)
    }

    @Test func processlessStopNeedsDurableIntentAndCannotBecomePTYEndOrChangePurpose() throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let store = try SessionStore(directory: url, managed: true)
        let terminal = HostedTerminalReference(host: HostReference(hostID: store.hostID, generation: UUID()), terminalID: TerminalSessionID())
        let ticket = OpenCodeServiceTicket(hostGeneration: terminal.host.generation, serviceGeneration: UUID(),
                                            leaseID: UUID(), launch: OpenCodeServiceLaunch(terminalID: terminal.terminalID, bridgeID: UUID()))
        let identity = HostConversationStopIdentity(recordID: SessionRecordID(), allocationID: UUID(), operationID: UUID(),
                                                     terminal: terminal, ticket: ticket, purpose: .userEnd)
        let receipt = try HostConversationStopReceipt(identity: identity, actionAdmissionClosed: true,
                                                       ownedWorkQuiesced: true, callbacksFenced: true)
        #expect(throws: SessionStoreError.invalidRecord) { try store.recordConversationStopIntent(identity) }
        let request = OpenCodeConversationRequest(workingDirectory: "/tmp/project")
        _ = try store.beginConversationCreate(id: identity.allocationID, recordID: identity.recordID,
            terminalID: identity.terminal.terminalID, request: request)
        #expect(throws: SessionStoreError.invalidRecord) { try store.recordConversationStop(receipt, cleanupConfirmed: true) }
        try store.recordConversationStopIntent(identity)
        #expect(try store.attemptCleanup(recordID: identity.recordID, terminalID: terminal.terminalID,
                                         host: terminal.host) == .unconfirmed)
        try store.recordConversationStop(receipt, cleanupConfirmed: false)
        #expect(try store.conversationStop(identity)?.cleanupConfirmed == false)
        #expect(throws: SessionStoreError.invalidRecord) { try store.recordConversationStop(receipt, cleanupConfirmed: true) }
        try store.recordAttemptCleanup(recordID: identity.recordID, terminalID: terminal.terminalID,
                                        host: terminal.host, state: .confirmed)
        try store.recordConversationStop(receipt, cleanupConfirmed: true)
        try store.recordConversationStop(receipt, cleanupConfirmed: false)
        #expect(try store.conversationStop(identity)?.cleanupConfirmed == true)
        let foreign = HostConversationStopIdentity(recordID: identity.recordID, allocationID: identity.allocationID,
                                                    operationID: identity.operationID, terminal: terminal, ticket: ticket,
                                                    purpose: .replacementRelease)
        #expect(try store.conversationStop(foreign) == nil)
        #expect(try store.scalar("SELECT count(*) FROM process_end_records") == 0)
    }
    @Test func managedSchemaThreeRejectsOldWritersWithoutMigrationButReadsValidatedHistory() throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let record = RetainedSession(generation: UUID(), terminal: TerminalSession(
            title: "old", workingDirectory: "/tmp", harness: .shell, process: .exited(code: 0)))
        do {
            let old = try SessionStore(directory: url)
            try old.claimNamespace(HostDeploymentNamespace.production)
            try old.save(record)
        }
        let db = url.appendingPathComponent("sessions.sqlite")
        let before = try Data(contentsOf: db)
        #expect(throws: SessionStoreError.incompatibleSchema) {
            try SessionStore(directory: url, managed: true, namespace: HostDeploymentNamespace.production)
        }
        #expect(try Data(contentsOf: db) == before)
        let reader = try SessionStore(directory: url, readOnly: true, managed: true,
                                      namespace: HostDeploymentNamespace.production)
        #expect(try reader.record(id: record.id) == record)
        #expect(throws: (any Error).self) { try reader.save(record) }
        let fresh = try directory(); defer { try? FileManager.default.removeItem(at: fresh) }
        let store = try SessionStore(directory: fresh, managed: true)
        #expect(store.schemaVersion == 3)
    }

    @Test(arguments: [SessionStore.ManagedLayout.compatibility, .surface])
    func freshManagedCataloguePublishesNormalPTYStartAndReopens(layout: SessionStore.ManagedLayout) throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let id = UUID(), recordID = SessionRecordID(), terminalID = TerminalSessionID()
        let terminal = TerminalSession(id: terminalID, title: "PTY", workingDirectory: "/tmp",
                                       harness: .shell, process: .running, recordID: recordID)
        let hostID: UUID
        do {
            let writer = try SessionStore(directory: url, managed: true, layout: layout)
            hostID = writer.hostID
            _ = try writer.beginOperation(id: id, recordID: recordID, terminalID: terminalID, intent: "fixture")
            try writer.recordOperationOutcome(id: id, state: .started, session: terminal)
        }
        let reader = try SessionStore(directory: url, readOnly: true, managed: true, layout: layout)
        #expect(reader.hostID == hostID)
        #expect(reader.schemaVersion == Int(layout.rawValue))
        #expect(try reader.operation(id: id)?.state == .started)
        #expect(try reader.operation(id: id)?.session == terminal)
    }

    @Test func validatedSchemaTwoIsReadOnlyAndRemainsByteIdenticalOnWritableRefusal() throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let record = RetainedSession(generation: UUID(), terminal: TerminalSession(
            title: "history", workingDirectory: "/tmp", harness: .shell, process: .exited(code: 0)))
        do {
            let fixture = try SessionStore(directory: url, managed: true)
            try fixture.save(record)
            for table in ["surface_replacement_attempts", "conversation_stop_intents", "conversation_stop_receipts", "conversation_contexts",
                          "agent_families", "agent_members", "agent_operations", "agent_events", "agent_requests", "agent_notices", "agent_control"] {
                try fixture.execute("DROP TABLE \(table)")
            }
            try fixture.execute("PRAGMA user_version=2")
        }
        let db = url.appendingPathComponent("sessions.sqlite"), before = try Data(contentsOf: url.appendingPathComponent("sessions.sqlite"))
        #expect(throws: SessionStoreError.incompatibleSchema) { try SessionStore(directory: url, managed: true) }
        #expect(try Data(contentsOf: db) == before)
        let reader = try SessionStore(directory: url, readOnly: true, managed: true)
        #expect(try reader.record(id: record.id) == record)
        #expect(try reader.upgradeContextRevision(recordID: record.id) == 0)
    }

    func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MH-store-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }
    @Test func persistenceDropsEphemeralBridgeAndRetainsRuntimeProvenance() throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let store = try SessionStore(directory: url)
        var launch = OpenCodeLaunchContext(workingDirectory: "/tmp", home: "/tmp")
        launch.bridgeID = UUID(); launch.profile = .v2_1_4; launch.reportedVersion = "2.1.4"; launch.databaseOverride = "history.db"
        var terminal = TerminalSession(title: "fixture", workingDirectory: "/tmp", harness: .opencode)
        terminal.openCodeResume = OpenCodeResumeContext(sessionID: HarnessSessionID("ses-root"), launch: launch)
        let record = RetainedSession(generation: UUID(), terminal: terminal)
        try store.save(record)
        let saved = try #require(try store.record(id: record.id)?.terminal.openCodeResume)
        #expect(saved.launch.bridgeID == nil)
        #expect(saved.launch.profile == .v2_1_4 && saved.launch.databaseOverride == "history.db")
        #expect(terminal.openCodeResume?.launch.bridgeID == launch.bridgeID)
    }

    @Test func committedMetadataAndAllHistorySurviveReopen() throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let generation = UUID()
        var firstID: SessionRecordID?
        do {
            let store = try SessionStore(directory: url)
            for index in 0..<150 {
                var terminal = TerminalSession(title: "fixture", workingDirectory: "/tmp", harness: .opencode,
                    process: .exited(code: 0), metadata: SessionMetadata(customName: "Saved \(index)", pinned: true))
                terminal.openCodeConfiguration = OpenCodeConfigurationReference(name: "Original", path: "/tmp/original.json")
                let record = RetainedSession(generation: generation, terminal: terminal)
                if index == 0 { firstID = record.id }
                try store.save(record)
            }
            #expect(try store.count() == 150)
        }
        let reopened = try SessionStore(directory: url)
        #expect(try reopened.count() == 150)
        let persistedID = try #require(firstID)
        let saved = try #require(try reopened.record(id: persistedID))
        #expect(saved.terminal.metadata?.customName == "Saved 0")
        #expect(saved.terminal.openCodeConfiguration?.path == "/tmp/original.json")
        #expect(try reopened.page(limit: 25, offset: 125).count == 25)
        let permissions = try FileManager.default.attributesOfItem(atPath: url.appendingPathComponent("sessions.sqlite").path)[.posixPermissions] as? NSNumber
        #expect(permissions?.intValue == 0o600)
    }
    @Test func newGenerationRetainsAndInterruptsFormerLiveAttempts() throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let old = UUID(), next = UUID()
        let store = try SessionStore(directory: url)
        let terminal = TerminalSession(title: "fixture", workingDirectory: "/tmp", harness: .shell, process: .running)
        let record = RetainedSession(generation: old, terminal: terminal)
        try store.save(record)
        try store.reconcile(generation: next)
        let recovered = try #require(try store.record(id: record.id))
        #expect(recovered.terminal.id == terminal.id)
        #expect(recovered.terminal.process == .interrupted)
        #expect(recovered.terminal.retentionReason == .interrupted)
        #expect(try store.count() == 1)
        #expect(try SessionStore(directory: url).hostID == store.hostID)
    }
    @Test func offlineReaderCannotWriteAndDifferentNamespaceCannotReconcile() throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let store = try SessionStore(directory: url)
        try store.claimNamespace("fixture.owner")
        let record = RetainedSession(generation: UUID(), terminal: TerminalSession(title: "fixture", workingDirectory: "/tmp", harness: .shell, process: .running))
        try store.save(record)
        let reader = try SessionStore(directory: url, readOnly: true)
        #expect(try reader.count() == 1)
        var modified = record
        modified.terminal.metadata?.customName = "Must not save"
        #expect(throws: (any Error).self) { try reader.save(modified) }
        #expect(throws: (any Error).self) { try store.claimNamespace("fixture.other") }
        #expect(try reader.record(id: record.id)?.terminal.process.isLive == true)
    }

    @Test func unsafeOrCorruptFilesArePreservedAndRejected() throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let data = Data("fixture corruption".utf8)
        let db = url.appendingPathComponent("sessions.sqlite")
        try data.write(to: db); try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: db.path)
        #expect(throws: (any Error).self) { try SessionStore(directory: url) }
        #expect(try Data(contentsOf: db) == data)
        let linked = url.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: url)
        #expect(throws: (any Error).self) { try SessionStore(directory: linked) }
    }
}
#endif
