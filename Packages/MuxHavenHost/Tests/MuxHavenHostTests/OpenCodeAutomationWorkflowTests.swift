import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite("OpenCode automation Host workflow")
struct OpenCodeAutomationWorkflowTests {
    @Test func successfulReplacementOnlyCreatesThenDeletesTheExactOriginal() async {
        let fixture = WorkflowFixture()
        let original = fixture.row("aut_original")
        let replacement = fixture.row("aut_new", name: "Updated")
        fixture.transport.getResults["aut_original"] = [.success(original)]
        fixture.transport.createResults = [.success(replacement)]
        fixture.transport.deleteResults = [.success(())]

        let response = await fixture.workflow.replace(.init(
            original: fixture.reference("aut_original"),
            draft: fixture.draft(name: "Updated")))
        guard case .replacement(let result) = response else {
            Issue.record("expected replacement result")
            return
        }
        #expect(result.outcome == .replaced)
        #expect(result.replacement?.automationID == "aut_new")
        #expect(result.replacementRow?.automationID == "aut_new")
        #expect(result.originalState == .absent)
        #expect(result.replacementState == .present(replacement))
        #expect(fixture.transport.calls == [
            .get("aut_original"),
            .create(.init(
                creator: original.creator,
                directory: original.directory,
                draft: fixture.draft(name: "Updated", target: .session(original.recipient!)))),
            .delete("aut_original"),
        ])
    }

    @Test func staleMissingOrIneligibleOriginalPerformsNoWrite() async {
        let cases: [(String, OpenCodeAutomationTransportError?, RowChange?)] = [
            ("stale", nil, nil),
            ("missing", .refused(.notFound), nil),
            ("paused", nil, .init(status: .paused)),
            ("done", nil, .init(status: .done)),
            ("shell", nil, .init(action: .shell(command: "true"))),
            ("event", nil, .init(trigger: .event(server: "mcp", event: "push", arguments: nil))),
        ]
        for test in cases {
            let fixture = WorkflowFixture(current: test.0 != "stale")
            if test.0 == "missing" {
                fixture.transport.getResults["aut_original"] = [.failure(test.1!)]
            } else if let change = test.2 {
                fixture.transport.getResults["aut_original"] =
                    [.success(fixture.row("aut_original", applying: change))]
            }
            let response = await fixture.workflow.replace(.init(
                original: fixture.reference("aut_original"),
                draft: fixture.draft()))
            guard case .replacement(let result) = response else {
                Issue.record("expected replacement result for \(test.0)")
                continue
            }
            if case .refused = result.outcome {} else {
                Issue.record("\(test.0) was not refused: \(result.outcome)")
            }
            let writes = fixture.transport.calls.filter {
                switch $0 { case .create, .delete, .pause, .resume: true; default: false }
            }
            #expect(writes.isEmpty, "\(test.0)")
        }
    }

    @Test func definitiveCreateRejectionLeavesOriginalUntouched() async {
        let fixture = WorkflowFixture()
        let original = fixture.row("aut_original")
        fixture.transport.getResults["aut_original"] = [.success(original)]
        fixture.transport.createResults = [.failure(OpenCodeAutomationTransportError.refused(.forbidden("denied")))]

        let response = await fixture.workflow.replace(.init(
            original: fixture.reference("aut_original"),
            draft: fixture.draft()))
        guard case .replacement(let result) = response else {
            Issue.record("expected replacement result")
            return
        }
        #expect(result.outcome == .refused(.forbidden("denied")))
        #expect(result.originalState == .present(original))
        #expect(fixture.transport.calls == [
            .get("aut_original"),
            .create(.init(creator: original.creator, directory: original.directory,
                          draft: fixture.draft(target: .session(original.recipient!)))),
        ])
        #expect(!fixture.transport.calls.contains(.delete("aut_original")))
    }

    @Test func ambiguousCreateIsNeverRetriedOrFollowedByDelete() async {
        let fixture = WorkflowFixture()
        let original = fixture.row("aut_original")
        fixture.transport.getResults["aut_original"] = [.success(original)]
        fixture.transport.createResults = [.failure(OpenCodeAutomationTransportError.uncertain(.outcomeUnknown))]

        let response = await fixture.workflow.replace(.init(
            original: fixture.reference("aut_original"),
            draft: fixture.draft()))
        guard case .replacement(let result) = response else {
            Issue.record("expected replacement result")
            return
        }
        #expect(result.outcome == .uncertain(.outcomeUnknown))
        #expect(result.originalState == .present(original))
        #expect(fixture.transport.createCalls == 1)
        #expect(!fixture.transport.calls.contains(.delete("aut_original")))
    }

    @Test func invalidOrRepeatedCreateIDNeverDeletes() async {
        for createdID in ["not_an_automation", "aut_original"] {
            let fixture = WorkflowFixture()
            let original = fixture.row("aut_original")
            fixture.transport.getResults["aut_original"] = [.success(original)]
            fixture.transport.createResults = [.success(fixture.row(createdID))]

            let response = await fixture.workflow.replace(.init(
                original: fixture.reference("aut_original"),
                draft: fixture.draft()))
            guard case .replacement(let result) = response else {
                Issue.record("expected replacement result")
                continue
            }
            #expect(result.outcome == .uncertain(.invalidResponse))
            #expect(!fixture.transport.calls.contains(.delete("aut_original")))
        }
    }

    @Test func failedDeleteReadsBothExactIDsAndReleasesBothSchedules() async {
        let fixture = WorkflowFixture()
        let original = fixture.row("aut_original")
        let replacement = fixture.row("aut_new")
        fixture.transport.getResults["aut_original"] = [.success(original), .success(original)]
        fixture.transport.getResults["aut_new"] = [.success(replacement)]
        fixture.transport.createResults = [.success(replacement)]
        fixture.transport.deleteResults = [.failure(OpenCodeAutomationTransportError.refused(.forbidden("denied")))]

        let response = await fixture.workflow.replace(.init(
            original: fixture.reference("aut_original"),
            draft: fixture.draft()))
        guard case .replacement(let result) = response else {
            Issue.record("expected replacement result")
            return
        }
        #expect(result.outcome == .replacementCreated(originalDeletion: .refused(.forbidden("denied"))))
        #expect(result.originalState == .present(original))
        #expect(result.replacementState == .present(replacement))
        #expect(fixture.transport.createCalls == 1)
        #expect(fixture.transport.deleteCalls == 1)
        // Only reads follow the failed DELETE; no pause, resume or second POST.
        #expect(fixture.transport.calls.suffix(2) == [.get("aut_original"), .get("aut_new")])
        #expect(!fixture.transport.calls.contains(.pause("aut_original")))
        #expect(!fixture.transport.calls.contains(.resume("aut_original")))
    }

    @Test func unconfirmedDeleteThatStillExistsReportsBothExactSchedules() async {
        let fixture = WorkflowFixture()
        let original = fixture.row("aut_original")
        let replacement = fixture.row("aut_new")
        fixture.transport.getResults["aut_original"] = [.success(original), .success(original)]
        fixture.transport.getResults["aut_new"] = [.success(replacement)]
        fixture.transport.createResults = [.success(replacement)]
        fixture.transport.deleteResults = [.failure(OpenCodeAutomationTransportError.uncertain(.outcomeUnknown))]

        let response = await fixture.workflow.replace(.init(
            original: fixture.reference("aut_original"),
            draft: fixture.draft()))
        guard case .replacement(let result) = response else {
            Issue.record("expected replacement result")
            return
        }
        #expect(result.outcome == .replacementCreated(
            originalDeletion: .uncertain(.outcomeUnknown)))
        #expect(result.originalState == .present(original))
        #expect(result.replacementState == .present(replacement))
        #expect(!fixture.transport.calls.contains(.pause("aut_original")))
        #expect(!fixture.transport.calls.contains(.resume("aut_original")))
        #expect(fixture.transport.deleteCalls == 1)
    }

    @Test func unconfirmedDeleteResolvedByExactReadIsReportedAsReplaced() async {
        let fixture = WorkflowFixture()
        let replacement = fixture.row("aut_new")
        fixture.transport.getResults["aut_original"] = [.success(fixture.row("aut_original")),
                                                        .failure(OpenCodeAutomationTransportError.refused(.notFound))]
        fixture.transport.getResults["aut_new"] = [.success(replacement)]
        fixture.transport.createResults = [.success(replacement)]
        fixture.transport.deleteResults = [.failure(OpenCodeAutomationTransportError.uncertain(.outcomeUnknown))]

        let response = await fixture.workflow.replace(.init(
            original: fixture.reference("aut_original"),
            draft: fixture.draft()))
        guard case .replacement(let result) = response else {
            Issue.record("expected replacement result")
            return
        }
        #expect(result.outcome == .replaced)
        #expect(result.originalState == .absent)
        #expect(result.replacementState == .present(replacement))
    }

    @Test func unverifiedCreatorScopeRefusesReplacementBeforeCreate() async {
        let fixture = WorkflowFixture()
        let original = fixture.row("aut_original")
        fixture.transport.getResults["aut_original"] = [.success(original)]
        let workflow = OpenCodeAutomationWorkflow(
            service: fixture.service, transport: fixture.transport,
            isCurrent: { true },
            now: { Date(timeIntervalSince1970: 1_000) },
            validateScope: { _, _, _ in
                .init(directory: nil, failure: .unsupportedAuthoring(.creatorScope))
            })

        let response = await workflow.replace(.init(
            original: fixture.reference("aut_original"),
            draft: fixture.draft()))
        guard case .replacement(let result) = response else {
            Issue.record("expected replacement result")
            return
        }
        #expect(result.outcome == .refused(.ineligibleReplacement(.creatorScope)))
        #expect(result.originalState == .present(original))
        #expect(fixture.transport.createCalls == 0)
        #expect(fixture.transport.deleteCalls == 0)
    }

    @Test func serviceChangeAfterCreatePreventsDelete() async {
        let fixture = WorkflowFixture()
        let original = fixture.row("aut_original")
        let replacement = fixture.row("aut_new")
        fixture.transport.getResults["aut_original"] = [.success(original)]
        fixture.transport.createResults = [.success(replacement)]
        // initial, after original read, after create
        fixture.current.set([true, true, false])
        fixture.transport.deleteResults = [.success(())]

        let response = await fixture.workflow.replace(.init(
            original: fixture.reference("aut_original"),
            draft: fixture.draft()))
        guard case .replacement(let result) = response else {
            Issue.record("expected replacement result")
            return
        }
        #expect(result.outcome == .uncertain(.serviceChanged))
        #expect(!fixture.transport.calls.contains(.delete("aut_original")))
    }

    @Test func reconcileDeletesOnlyTheOriginalAndNeverCreates() async {
        let fixture = WorkflowFixture()
        let original = fixture.row("aut_original")
        let replacement = fixture.row("aut_new")
        fixture.transport.getResults["aut_original"] = [.success(original)]
        fixture.transport.getResults["aut_new"] = [.success(replacement)]
        fixture.transport.deleteResults = [.success(())]

        let response = await fixture.workflow.reconcile(.init(
            original: fixture.reference("aut_original"),
            replacement: fixture.reference("aut_new")))
        guard case .replacement(let result) = response else {
            Issue.record("expected replacement result")
            return
        }
        #expect(result.outcome == .replaced)
        #expect(fixture.transport.createCalls == 0)
        #expect(fixture.transport.deleteCalls == 1)
        #expect(fixture.transport.calls == [.get("aut_original"), .get("aut_new"),
                                            .delete("aut_original")])
    }

    @Test func reconcileRefusesMissingOrStaleReplacementWithoutWriting() async {
        let missing = WorkflowFixture()
        missing.transport.getResults["aut_original"] = [.success(missing.row("aut_original"))]
        missing.transport.getResults["aut_new"] =
            [.failure(OpenCodeAutomationTransportError.refused(.notFound))]
        let missingResponse = await missing.workflow.reconcile(.init(
            original: missing.reference("aut_original"),
            replacement: missing.reference("aut_new")))
        guard case .replacement(let missingResult) = missingResponse else {
            Issue.record("expected replacement result")
            return
        }
        #expect(missingResult.outcome == .refused(.replacementMissing))
        #expect(missing.transport.deleteCalls == 0)

        let stale = WorkflowFixture(current: false)
        let staleResponse = await stale.workflow.reconcile(.init(
            original: stale.reference("aut_original"),
            replacement: stale.reference("aut_new")))
        guard case .replacement(let staleResult) = staleResponse else {
            Issue.record("expected replacement result")
            return
        }
        #expect(staleResult.outcome == .refused(.staleService))
        #expect(stale.transport.calls.isEmpty)
    }

    @Test func catalogueRetainsUnsupportedDisabledFailedAndEmptyServices() async {
        let unsupported = WorkflowFixture(version: "2.3.2")
        let unsupportedSection = await unsupported.workflow.catalogue(scope: .all)
        #expect(unsupportedSection.availability == .unsupported(version: "2.3.2"))
        #expect(unsupported.transport.calls.isEmpty)

        let disabled = WorkflowFixture()
        disabled.transport.gateResults = [.success(.init(automationsEnabled: false, commandAvailable: false))]
        let disabledSection = await disabled.workflow.catalogue(scope: .directory("/work/project"))
        #expect(disabledSection.availability == .disabled)
        #expect(disabledSection.automationCommandAvailable == false)
        #expect(disabled.transport.calls == [.gate("/work/project")])

        let failed = WorkflowFixture()
        failed.transport.listResults = [.failure(OpenCodeAutomationTransportError.refused(.unavailable))]
        let failedSection = await failed.workflow.catalogue(scope: .all)
        #expect(failedSection.availability == .unknown)
        #expect(failedSection.failure == .unavailable)
        #expect(failedSection.rows.isEmpty)

        let empty = WorkflowFixture()
        empty.transport.listResults = [.success([])]
        let emptySection = await empty.workflow.catalogue(scope: .all)
        #expect(emptySection.availability == .enabled)
        #expect(emptySection.failure == nil)
        #expect(emptySection.rows.isEmpty)
    }

    @Test func scopedGateFailureStillListsRowsWithoutClaimingEnabled() async {
        let fixture = WorkflowFixture()
        let row = fixture.row("aut_1")
        fixture.transport.gateResults = [.failure(OpenCodeAutomationTransportError.refused(.unavailable))]
        fixture.transport.listResults = [.success([row])]
        let section = await fixture.workflow.catalogue(scope: .directory("/work"))
        #expect(section.availability == .unknown)
        #expect(section.failure == .unavailable)
        #expect(section.rows.map(\.automationID) == ["aut_1"])
    }

    @Test func directShellAndEventCreateAreRefusedBeforeAnyTransportCall() async {
        let fixture = WorkflowFixture()
        let shell = OpenCodeAutomationDraft(
            name: "Shell", trigger: .every(every: "1 minute", timeZone: nil),
            action: .shell(command: "true"))
        let shellResponse = await fixture.workflow.create(.init(
            service: fixture.service, draft: shell,
            creator: HarnessSessionID("ses_creator"), directory: "/work/project"))
        guard case .mutation(let shellResult) = shellResponse else {
            Issue.record("expected mutation result")
            return
        }
        #expect(shellResult.outcome == .refused(.unsupportedAuthoring(.shellAction)))

        let event = OpenCodeAutomationDraft(
            name: "Event", trigger: .event(server: "mcp", event: "push", arguments: nil),
            action: .prompt(text: "Review", target: nil))
        let eventResponse = await fixture.workflow.create(.init(
            service: fixture.service, draft: event,
            creator: HarnessSessionID("ses_creator"), directory: "/work/project"))
        guard case .mutation(let eventResult) = eventResponse else {
            Issue.record("expected mutation result")
            return
        }
        #expect(eventResult.outcome == .refused(.unsupportedAuthoring(.eventWatch)))
        #expect(fixture.transport.calls.isEmpty)
    }

    @Test func managedCreatorScopeDerivesAndVerifiesTheExactFolder() {
        let root = OpenCodeAutomationJumpTarget(
            terminalID: TerminalSessionID(), session: HarnessSessionID("ses_creator"),
            directory: "/work/project")
        let derived = LocalTerminalHost.resolveAutomationScope(
            creator: HarnessSessionID("ses_creator"), directory: nil, managedRoot: root,
            requireFolderMatch: true)
        #expect(derived.failure == nil)
        #expect(derived.directory == "/work/project")

        let sameFolder = LocalTerminalHost.resolveAutomationScope(
            creator: HarnessSessionID("ses_creator"), directory: "/work/project/.", managedRoot: root,
            requireFolderMatch: true)
        #expect(sameFolder.failure == nil)
        #expect(sameFolder.directory == "/work/project")

        let otherFolder = LocalTerminalHost.resolveAutomationScope(
            creator: HarnessSessionID("ses_creator"), directory: "/work/other", managedRoot: root,
            requireFolderMatch: true)
        #expect(otherFolder.failure == .unsupportedAuthoring(.creatorScope))
        #expect(otherFolder.directory == nil)

        // Creation ignores the editor's service-folder display; the selected
        // managed creator remains the location authority.
        let createFromServiceFolder = LocalTerminalHost.resolveAutomationScope(
            creator: HarnessSessionID("ses_creator"), directory: "/Users/synthetic", managedRoot: root,
            requireFolderMatch: false)
        #expect(createFromServiceFolder.failure == nil)
        #expect(createFromServiceFolder.directory == "/work/project")

        let unmanaged = LocalTerminalHost.resolveAutomationScope(
            creator: HarnessSessionID("ses_creator"), directory: "/work/project", managedRoot: nil,
            requireFolderMatch: true)
        #expect(unmanaged.failure == .unsupportedAuthoring(.creatorScope))

        let noCreator = LocalTerminalHost.resolveAutomationScope(
            creator: nil, directory: "/work/project", managedRoot: nil,
            requireFolderMatch: false)
        #expect(noCreator.failure == nil)
        #expect(noCreator.directory == "/work/project")

        let noFolder = LocalTerminalHost.resolveAutomationScope(
            creator: nil, directory: nil, managedRoot: nil,
            requireFolderMatch: false)
        #expect(noFolder.failure == .unsupportedAuthoring(.invalidDirectory))
    }

    @Test func replacementDraftPreservesOriginalRecipientWhenTargetIsOmitted() async {
        let fixture = WorkflowFixture()
        let original = fixture.row("aut_original")
        fixture.transport.getResults["aut_original"] = [.success(original)]
        fixture.transport.createResults = [.success(fixture.row("aut_new"))]
        fixture.transport.deleteResults = [.success(())]
        _ = await fixture.workflow.replace(.init(
            original: fixture.reference("aut_original"),
            draft: .init(name: "Updated",
                         trigger: .every(every: "2 hours", timeZone: "UTC"),
                         action: .prompt(text: "Updated prompt", target: nil))))
        guard case .create(let payload) = fixture.transport.calls.first(where: {
            if case .create = $0 { return true }
            return false
        }) else {
            Issue.record("no create call")
            return
        }
        #expect(payload.draft.action == .prompt(text: "Updated prompt",
                                                target: .session(original.recipient!)))
        #expect(payload.creator == original.creator)
        #expect(payload.directory == original.directory)
    }
}

private final class WorkflowFixture: @unchecked Sendable {
    let service: OpenCodeAutomationService
    let transport: FakeAutomationTransport
    let current: LockedCurrent
    let workflow: OpenCodeAutomationWorkflow

    init(version: String = "2.4.3", current: Bool = true) {
        service = OpenCodeAutomationService(
            hostID: UUID(), hostGeneration: UUID(), serviceGeneration: UUID(),
            version: version, serverDirectory: "/Users/synthetic")
        transport = FakeAutomationTransport()
        let currentState = LockedCurrent(current)
        self.current = currentState
        workflow = OpenCodeAutomationWorkflow(
            service: service, transport: transport,
            isCurrent: { currentState.next() },
            now: { Date(timeIntervalSince1970: 1_000) })
    }

    func reference(_ id: String) -> OpenCodeAutomationReference {
        .init(service: service, automationID: id)
    }

    func row(_ id: String, name: String = "Build check",
             status: OpenCodeAutomationStatus = .active) -> OpenCodeAutomationRow {
        OpenCodeAutomationRow(
            automationID: id, name: name, projectID: "prj_test",
            creator: HarnessSessionID("ses_creator"), directory: "/work/project",
            trigger: .every(every: "1 hour", timeZone: "UTC"), timeZone: "UTC",
            action: .prompt(text: "Review", target: .session(HarnessSessionID("ses_target"))),
            expiresAt: nil, status: status, nextDueAt: Date(timeIntervalSince1970: 2_000),
            runCount: 1, lastRunAt: nil, lastOutcome: nil, lastOutput: nil,
            createdAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 1_000))
    }

    func row(_ id: String, applying change: RowChange) -> OpenCodeAutomationRow {
        var row = row(id)
        if let status = change.status { row.status = status }
        if let action = change.action { row.action = action }
        if let trigger = change.trigger { row.trigger = trigger }
        return row
    }

    func draft(name: String = "Updated", target: OpenCodeAutomationTarget? = nil) -> OpenCodeAutomationDraft {
        .init(name: name, trigger: .every(every: "1 hour", timeZone: "UTC"),
              action: .prompt(text: "Review", target: target))
    }
}

private struct RowChange {
    var status: OpenCodeAutomationStatus?
    var action: OpenCodeAutomationAction?
    var trigger: OpenCodeAutomationTrigger?

    init(status: OpenCodeAutomationStatus? = nil,
         action: OpenCodeAutomationAction? = nil,
         trigger: OpenCodeAutomationTrigger? = nil) {
        self.status = status
        self.action = action
        self.trigger = trigger
    }
}

private final class LockedCurrent: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool]

    init(_ defaultValue: Bool) { values = [defaultValue] }

    func set(_ newValues: [Bool]) { lock.withLock { values = newValues } }

    func next() -> Bool {
        lock.withLock {
            if values.count > 1 { return values.removeFirst() }
            return values.first ?? false
        }
    }
}

private enum AutomationCall: Equatable {
    case list(String?)
    case get(String)
    case create(OpenCodeAutomationCreatePayload)
    case pause(String)
    case resume(String)
    case delete(String)
    case gate(String)
}

private final class FakeAutomationTransport: OpenCodeAutomationTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var callsStorage: [AutomationCall] = []
    private var listResultsStorage: [Result<[OpenCodeAutomationRow], any Error>] = []
    private var getResultsStorage: [String: [Result<OpenCodeAutomationRow, any Error>]] = [:]
    private var createResultsStorage: [Result<OpenCodeAutomationRow, any Error>] = []
    private var pauseResultsStorage: [Result<OpenCodeAutomationRow, any Error>] = []
    private var resumeResultsStorage: [Result<OpenCodeAutomationRow, any Error>] = []
    private var deleteResultsStorage: [Result<Void, any Error>] = []
    private var gateResultsStorage: [Result<OpenCodeAutomationScopedGate, any Error>] = []

    var calls: [AutomationCall] { lock.withLock { callsStorage } }
    var createCalls: Int {
        lock.withLock { callsStorage.filter { if case .create = $0 { true } else { false } }.count }
    }
    var deleteCalls: Int {
        lock.withLock { callsStorage.filter { if case .delete = $0 { true } else { false } }.count }
    }

    var listResults: [Result<[OpenCodeAutomationRow], any Error>] {
        get { lock.withLock { listResultsStorage } }
        set { lock.withLock { listResultsStorage = newValue } }
    }
    var getResults: [String: [Result<OpenCodeAutomationRow, any Error>]] {
        get { lock.withLock { getResultsStorage } }
        set { lock.withLock { getResultsStorage = newValue } }
    }
    var createResults: [Result<OpenCodeAutomationRow, any Error>] {
        get { lock.withLock { createResultsStorage } }
        set { lock.withLock { createResultsStorage = newValue } }
    }
    var pauseResults: [Result<OpenCodeAutomationRow, any Error>] {
        get { lock.withLock { pauseResultsStorage } }
        set { lock.withLock { pauseResultsStorage = newValue } }
    }
    var resumeResults: [Result<OpenCodeAutomationRow, any Error>] {
        get { lock.withLock { resumeResultsStorage } }
        set { lock.withLock { resumeResultsStorage = newValue } }
    }
    var deleteResults: [Result<Void, any Error>] {
        get { lock.withLock { deleteResultsStorage } }
        set { lock.withLock { deleteResultsStorage = newValue } }
    }
    var gateResults: [Result<OpenCodeAutomationScopedGate, any Error>] {
        get { lock.withLock { gateResultsStorage } }
        set { lock.withLock { gateResultsStorage = newValue } }
    }

    func list(directory: String?) async throws -> [OpenCodeAutomationRow] {
        record(.list(directory))
        let result: Result<[OpenCodeAutomationRow], any Error>? = lock.withLock {
            listResultsStorage.isEmpty ? nil : listResultsStorage.removeFirst()
        }
        guard let result else { throw OpenCodeAutomationTransportError.refused(.unavailable) }
        return try result.get()
    }

    func get(_ automationID: String) async throws -> OpenCodeAutomationRow {
        record(.get(automationID))
        let result: Result<OpenCodeAutomationRow, any Error>? = lock.withLock {
            guard var results = getResultsStorage[automationID], !results.isEmpty else { return nil }
            let result = results.removeFirst()
            getResultsStorage[automationID] = results
            return result
        }
        guard let result else { throw OpenCodeAutomationTransportError.refused(.notFound) }
        return try result.get()
    }

    func create(_ payload: OpenCodeAutomationCreatePayload) async throws -> OpenCodeAutomationRow {
        record(.create(payload))
        let result: Result<OpenCodeAutomationRow, any Error>? = lock.withLock {
            createResultsStorage.isEmpty ? nil : createResultsStorage.removeFirst()
        }
        guard let result else { throw OpenCodeAutomationTransportError.refused(.unavailable) }
        return try result.get()
    }

    func pause(_ automationID: String) async throws -> OpenCodeAutomationRow {
        record(.pause(automationID))
        let result: Result<OpenCodeAutomationRow, any Error>? = lock.withLock {
            pauseResultsStorage.isEmpty ? nil : pauseResultsStorage.removeFirst()
        }
        guard let result else { throw OpenCodeAutomationTransportError.refused(.unavailable) }
        return try result.get()
    }

    func resume(_ automationID: String) async throws -> OpenCodeAutomationRow {
        record(.resume(automationID))
        let result: Result<OpenCodeAutomationRow, any Error>? = lock.withLock {
            resumeResultsStorage.isEmpty ? nil : resumeResultsStorage.removeFirst()
        }
        guard let result else { throw OpenCodeAutomationTransportError.refused(.unavailable) }
        return try result.get()
    }

    func delete(_ automationID: String) async throws {
        record(.delete(automationID))
        let result: Result<Void, any Error>? = lock.withLock {
            deleteResultsStorage.isEmpty ? nil : deleteResultsStorage.removeFirst()
        }
        guard let result else { throw OpenCodeAutomationTransportError.refused(.notFound) }
        try result.get()
    }

    func scopedGate(directory: String) async throws -> OpenCodeAutomationScopedGate {
        record(.gate(directory))
        let result: Result<OpenCodeAutomationScopedGate, any Error>? = lock.withLock {
            gateResultsStorage.isEmpty ? nil : gateResultsStorage.removeFirst()
        }
        guard let result else {
            throw OpenCodeAutomationTransportError.refused(.unavailable)
        }
        return try result.get()
    }

    private func record(_ call: AutomationCall) { lock.withLock { callsStorage.append(call) } }
}
