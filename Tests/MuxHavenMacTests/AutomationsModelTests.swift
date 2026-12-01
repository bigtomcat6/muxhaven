#if os(macOS)
import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing
@testable import MuxHavenMac

@MainActor
struct AutomationsModelTests {
    private func service(version: String = "2.4.3") -> OpenCodeAutomationService {
        OpenCodeAutomationService(
            hostID: UUID(), hostGeneration: UUID(), serviceGeneration: UUID(),
            version: version, serverDirectory: "/tmp/automation-service"
        )
    }

    private func row(
        id: String = "aut_one",
        status: OpenCodeAutomationStatus = .active,
        trigger: OpenCodeAutomationTrigger = .every(every: "1 hour", timeZone: "UTC"),
        action: OpenCodeAutomationAction = .prompt(text: "Review", target: .session(HarnessSessionID("ses_target"))),
        creator: HarnessSessionID? = HarnessSessionID("ses_creator"),
        creatorJump: OpenCodeAutomationJump? = nil
    ) -> OpenCodeAutomationRow {
        OpenCodeAutomationRow(
            automationID: id, name: "Build check", projectID: "prj_test", creator: creator,
            directory: "/tmp/automation-service/project", trigger: trigger, timeZone: "UTC",
            action: action, expiresAt: nil, status: status,
            nextDueAt: Date(timeIntervalSince1970: 1), runCount: 2,
            lastRunAt: Date(timeIntervalSince1970: 2), lastOutcome: .fired,
            lastOutput: "output", createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 2), creatorJump: creatorJump
        )
    }

    private func section(rows: [OpenCodeAutomationRow],
                         availability: OpenCodeAutomationAvailability = .enabled,
                         failure: OpenCodeAutomationFailure? = nil,
                         creators: [OpenCodeAutomationJump] = []) -> OpenCodeAutomationServiceSection {
        OpenCodeAutomationServiceSection(
            service: service(), availability: availability,
            automationCommandAvailable: true, rows: rows, failure: failure,
            creators: creators
        )
    }

    private func catalogue(_ sections: [OpenCodeAutomationServiceSection],
                           supported: Bool = true) -> OpenCodeAutomationCatalogue {
        let host = sections.first?.service ?? service()
        return OpenCodeAutomationCatalogue(
            scope: .all,
            hosts: [OpenCodeAutomationHostStatus(
                host: OpenCodeAutomationHost(hostID: host.hostID, hostGeneration: host.hostGeneration),
                supported: supported)],
            services: sections, observedAt: Date(timeIntervalSince1970: 10))
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("condition did not become true")
    }

    private func waitForSleep(_ clock: PollClock) async {
        for _ in 0..<400 {
            if await clock.sleepCount == 1 { return }
            await Task.yield()
        }
        Issue.record("poll did not start")
    }

    @Test func cronRecognitionUsesCommonFormsAndKeepsRawFallback() {
        #expect(AutomationCron.summary("* * * * *") == .everyMinute)
        #expect(AutomationCron.summary("*/15 * * * *") == .everyMinutes(15))
        #expect(AutomationCron.summary("5 * * * *") == .hourly(minute: 5))
        #expect(AutomationCron.summary("30 9 * * *") == .daily(hour: 9, minute: 30))
        #expect(AutomationCron.summary("0 9 * * 1-5") == .weekdays(hour: 9, minute: 0))
        #expect(AutomationCron.summary("0 9 * * 1") == .weekly(day: 1, hour: 9, minute: 0))
        #expect(AutomationCron.summary("0 9 1 * *") == .monthly(day: 1, hour: 9, minute: 0))
        #expect(AutomationCron.summary("0 9 * * 1,2") == .raw("0 9 * * 1,2"))
        #expect(AutomationCron.summary("0 9 * *") == .raw("0 9 * *"))
    }

    @Test func emptySectionDraftUsesScopedCommandWithoutDisablingDirectAuthoring() async {
        let service = service()
        let section = OpenCodeAutomationServiceSection(service: service, availability: .enabled,
            automationCommandAvailable: false, rows: [])
        let provider = ControlledProvider()
        provider.autoCatalogue = true
        provider.catalogueResponse = .catalogue(catalogue([section]))
        let model = AutomationsModel(provider: provider)
        model.setVisible(true)
        defer { model.setVisible(false) }
        await waitUntil { model.services.count == 1 }
        let destination = AutomationDraftDestination(service: service, directory: service.serverDirectory)
        #expect(!model.canOpenDraft(at: destination))
        model.requestFolderGate(service: service, directory: destination.directory)
        await waitUntil { model.folderGate(for: service, directory: destination.directory)?.isEnabled == true }
        #expect(model.draftCommandAvailable(at: destination) == false)
        #expect(!model.canOpenDraft(at: destination))

        let enabled = OpenCodeAutomationServiceSection(service: service, availability: .enabled,
            automationCommandAvailable: true, rows: [])
        provider.catalogueResponse = .catalogue(catalogue([enabled]))
        model.requestFolderGate(service: service, directory: destination.directory)
        await waitUntil { model.canOpenDraft(at: destination) }
        #expect(model.services == [section])
    }

    @Test func groupsKeepTypedOrderAndUnknownRows() {
        let section = section(rows: [
            row(id: "active"),
            row(id: "paused", status: .paused),
            row(id: "done", status: .done),
            row(id: "unknown", status: .unknown("future")),
        ])
        #expect(section.groups.map(\.status) == [.active, .paused, .done, .unknown])
        #expect(section.groups.map { $0.rows.map(\.automationID) }
                == [["active"], ["paused"], ["done"], ["unknown"]])
    }

    @Test func replacementEligibilityRejectsPausedShellEventAndUnknownForms() {
        let paused = section(rows: [row(status: .paused)])
        #expect(AutomationRowPresentation.editability(for: paused.rows[0], section: paused)
                == .disabled(.core(.inactive)))
        let shell = section(rows: [row(action: .shell(command: "true"))])
        #expect(AutomationRowPresentation.editability(for: shell.rows[0], section: shell)
                == .disabled(.core(.shellAction)))
        let event = section(rows: [row(trigger: .event(server: "mcp", event: "push", arguments: nil))])
        #expect(AutomationRowPresentation.editability(for: event.rows[0], section: event)
                == .disabled(.core(.eventTrigger)))
        let unknownTrigger = section(rows: [row(trigger: .unknown(type: "future"))])
        #expect(AutomationRowPresentation.editability(for: unknownTrigger.rows[0], section: unknownTrigger)
                == .disabled(.core(.unknownTrigger)))
        let active = section(rows: [row()])
        #expect(AutomationRowPresentation.editability(for: active.rows[0], section: active).isEnabled)
    }

    @Test func unavailableAndUnknownServiceStatesStayVisible() async {
        let disabled = section(rows: [], availability: .disabled)
        let unsupported = section(rows: [], availability: .unsupported(version: "2.3.2"))
        let unknown = section(rows: [row(id: "retained")], availability: .unknown,
                              failure: .unavailable)
        let model = AutomationsModel(provider: ImmediateProvider(
            response: .catalogue(catalogue([disabled, unsupported, unknown]))
        ))
        model.setVisible(true)
        await waitUntil { model.services.count == 3 }
        #expect(model.hostState == .available)
        #expect(model.services.map(\.availability) == [.disabled, .unsupported(version: "2.3.2"), .unknown])
        #expect(model.services[2].failure == .unavailable)
        #expect(model.services[2].rows.map(\.automationID) == ["retained"])
    }

    @Test func unsupportedHostShowsGateInsteadOfEmptyCatalogue() async {
        let model = AutomationsModel(provider: ImmediateProvider(response: .failure(.unsupportedHost)))
        model.setVisible(true)
        await waitUntil { model.hostState == .unsupported }
        #expect(model.services.isEmpty)
        #expect(model.hostState == .unsupported)
    }

    @Test func selectedFolderGateIsExactAndLeavesTheSharedServiceEnabled() async {
        let service = service()
        let selected = row(id: "aut_selected", creatorJump: nil)
        let enabled = OpenCodeAutomationServiceSection(
            service: service, availability: .enabled, automationCommandAvailable: true,
            rows: [selected], failure: nil, creators: [])
        let disabled = OpenCodeAutomationServiceSection(
            service: service, availability: .disabled, automationCommandAvailable: false,
            rows: [], failure: nil, creators: [])
        let host = OpenCodeAutomationHostStatus(
            host: OpenCodeAutomationHost(hostID: service.hostID,
                                         hostGeneration: service.hostGeneration),
            supported: true)
        let provider = SequencedProvider([
            .catalogue(catalogue([enabled])),
            .catalogue(OpenCodeAutomationCatalogue(
                scope: .directory(selected.directory), hosts: [host],
                services: [disabled], observedAt: Date(timeIntervalSince1970: 11))),
        ])
        let model = AutomationsModel(provider: provider)
        model.setVisible(true)
        await waitUntil { model.services.count == 1 }
        model.selectedReference = OpenCodeAutomationReference(
            service: service, automationID: selected.automationID)
        await waitUntil {
            model.folderGate(for: service, directory: selected.directory) == .disabled
        }
        #expect(provider.requests.last == .catalogue(.directory(selected.directory)))
        // Scoped evidence must never turn the shared service off.
        #expect(model.services.first?.availability == .enabled)
        #expect(model.services.first?.rows.map(\.automationID) == ["aut_selected"])
    }

    @Test func selectedCreatorFolderGateBlocksAuthoringWithoutChangingTheService() async {
        let service = service()
        let creator = OpenCodeAutomationJump(
            serviceGeneration: service.serviceGeneration, terminalID: TerminalSessionID(),
            session: HarnessSessionID("ses_managed"), directory: "/tmp/disabled-folder")
        let enabled = OpenCodeAutomationServiceSection(
            service: service, availability: .enabled, automationCommandAvailable: true,
            rows: [], failure: nil, creators: [creator])
        let disabled = OpenCodeAutomationServiceSection(
            service: service, availability: .disabled, automationCommandAvailable: false,
            rows: [], failure: nil, creators: [])
        let host = OpenCodeAutomationHostStatus(
            host: OpenCodeAutomationHost(hostID: service.hostID,
                                         hostGeneration: service.hostGeneration),
            supported: true)
        let provider = SequencedProvider([
            .catalogue(catalogue([enabled])),
            .catalogue(OpenCodeAutomationCatalogue(
                scope: .directory(creator.directory), hosts: [host],
                services: [disabled], observedAt: Date(timeIntervalSince1970: 11))),
        ])
        let model = AutomationsModel(provider: provider)
        model.setVisible(true)
        await waitUntil { model.services.count == 1 }
        model.beginCreate(service: service)
        await waitUntil {
            model.folderGate(for: service, directory: creator.directory) == .disabled
        }
        let editor = model.editor
        editor?.name = "Automation"
        editor?.scheduleKind = .every
        editor?.intervalValue = 1
        editor?.intervalUnit = .hours
        editor?.actionKind = .prompt
        editor?.actionText = "Do work"
        model.submitEditor()
        #expect(provider.requests.filter {
            if case .create = $0 { return true }
            return false
        }.isEmpty)
        #expect(editor?.problem == Strings.automationServiceDisabled)
        #expect(model.services.first?.availability == .enabled)
    }

    @Test func hostReadFailureRetainsPreviouslyLoadedSections() async {
        let provider = SequencedProvider([
            .catalogue(catalogue([section(rows: [row()])])),
            .failure(.unavailable),
        ])
        let model = AutomationsModel(provider: provider)
        model.setVisible(true)
        await waitUntil { model.services.count == 1 }
        model.requestRefresh()
        await waitUntil { model.problem != nil }
        #expect(model.services.count == 1)
        #expect(model.services[0].rows.count == 1)
        #expect(model.problem == AutomationFailureText.message(.unavailable))
    }

    @Test func pollingRunsOnlyWhileVisibleAndCoalescesRefresh() async throws {
        let provider = SequencedProvider(Array(repeating: .catalogue(catalogue([section(rows: [row()])])),
                                              count: 8))
        let clock = PollClock()
        let model = AutomationsModel(provider: provider, sleep: { try await clock.sleep($0) })
        model.setVisible(true)
        await waitUntil { provider.count == 1 }
        await waitForSleep(clock)

        await clock.resume()
        await waitUntil { provider.count == 2 }
        model.setVisible(false)
        await clock.resume()
        try await Task.sleep(for: .milliseconds(20))
        #expect(provider.count == 2)

        model.requestRefresh()
        try await Task.sleep(for: .milliseconds(20))
        #expect(provider.count == 2)
    }

    @Test func coalescedRefreshesDoNotOverlapAndLastReplyWins() async {
        let first = section(rows: [row(id: "first")])
        let second = section(rows: [row(id: "second")])
        let provider = ControlledProvider()
        let model = AutomationsModel(provider: provider)
        model.setVisible(true)
        await waitUntil { provider.loadCount == 1 }
        model.requestRefresh()
        model.requestRefresh()
        provider.respond(.catalogue(catalogue([first])))
        await waitUntil { provider.loadCount == 2 }
        #expect(provider.maxConcurrent == 1)
        provider.respond(.catalogue(catalogue([second])))
        await waitUntil { model.services.first?.rows.first?.automationID == "second" }
        #expect(provider.loadCount == 2)
    }

    @Test func hiddenWindowRejectsInFlightReplyAndRefreshesOnReturn() async {
        let provider = ControlledProvider()
        let model = AutomationsModel(provider: provider)
        model.setVisible(true)
        await waitUntil { provider.loadCount == 1 }
        model.setVisible(false)
        provider.respond(.catalogue(catalogue([section(rows: [row(id: "stale")])])))
        #expect(model.services.isEmpty)

        model.setVisible(true)
        await waitUntil { provider.loadCount == 2 }
        provider.respond(.catalogue(catalogue([section(rows: [row(id: "current")])])))
        await waitUntil { model.services.first?.rows.first?.automationID == "current" }
    }

    @Test func closingWindowDoesNotAbandonConfirmedMutationOrDuplicateIt() async {
        let row = row()
        let section = section(rows: [row])
        let provider = ControlledProvider()
        provider.autoCatalogue = true
        provider.catalogueResponse = .catalogue(catalogue([section]))
        let model = AutomationsModel(provider: provider)
        model.setVisible(true)
        await waitUntil { model.services.count == 1 }
        await waitUntil { provider.loadCount == 1 }

        model.pause(row, in: section)
        model.pause(row, in: section)
        await waitUntil { provider.pauseCount == 1 }
        model.setVisible(false)
        provider.respondMutation(.init(service: section.service, automationID: row.automationID,
                                             row: row, outcome: .succeeded))
        await waitUntil { model.mutatingReferences.isEmpty }
        #expect(model.needsRefreshWhenVisible)
        #expect(provider.loadCount == 1)
        #expect(provider.pauseCount == 1)

        model.setVisible(true)
        await waitUntil { provider.loadCount == 2 }
        provider.respond(.catalogue(catalogue([section])))
        #expect(model.services.count == 1)
    }

    @Test func creatorCandidatesComeOnlyFromTheHostSection() {
        let service = service()
        let jump = OpenCodeAutomationJump(
            serviceGeneration: service.serviceGeneration, terminalID: TerminalSessionID(),
            session: HarnessSessionID("ses_managed"), directory: service.serverDirectory
        )
        let rowOnly = OpenCodeAutomationServiceSection(
            service: service, availability: .enabled, automationCommandAvailable: true,
            rows: [row(creatorJump: jump)], failure: nil, creators: []
        )
        #expect(AutomationRowPresentation.creatorCandidates(in: rowOnly).isEmpty)
        let withCreator = OpenCodeAutomationServiceSection(
            service: service, availability: .enabled, automationCommandAvailable: true,
            rows: [], failure: nil, creators: [jump]
        )
        #expect(AutomationRowPresentation.creatorCandidates(in: withCreator)
            .map(\.id) == [HarnessSessionID("ses_managed")])
    }

    @Test func firstGuiCreationUsesHostManagedCreatorForZeroRowService() async {
        let service = service()
        let creator = OpenCodeAutomationJump(
            serviceGeneration: service.serviceGeneration, terminalID: TerminalSessionID(),
            session: HarnessSessionID("ses_managed"), directory: service.serverDirectory
        )
        let section = OpenCodeAutomationServiceSection(
            service: service, availability: .enabled, automationCommandAvailable: true,
            rows: [], failure: nil, creators: [creator]
        )
        let provider = ControlledProvider()
        provider.autoCatalogue = true
        provider.catalogueResponse = .catalogue(catalogue([section]))
        provider.createResponse = .mutation(OpenCodeAutomationMutationResult(
            service: service, automationID: "aut_first", row: nil, outcome: .succeeded
        ))
        let model = AutomationsModel(provider: provider)
        model.setVisible(true)
        await waitUntil { model.services.count == 1 }
        #expect(model.services[0].rows.isEmpty)
        #expect(AutomationRowPresentation.creatorCandidates(in: section).count == 1)

        model.beginCreate(service: service)
        let editor = model.editor
        #expect(editor != nil)
        editor?.name = "First automation"
        editor?.scheduleKind = .every
        editor?.intervalValue = 1
        editor?.intervalUnit = .hours
        editor?.actionKind = .prompt
        editor?.actionText = "Do work"
        await waitUntil {
            model.folderGate(for: service, directory: creator.directory)?.isEnabled == true
        }
        model.submitEditor()
        await waitUntil { provider.createRequests.count == 1 }
        let request = provider.createRequests[0]
        #expect(request.service == service)
        #expect(request.creator == creator.session)
        #expect(request.directory == creator.directory)
        provider.respondCreate()
        await waitUntil { model.editor == nil }
    }

    @Test func emptyCreatorListKeepsCreateGated() async {
        let service = service()
        let section = OpenCodeAutomationServiceSection(
            service: service, availability: .enabled, automationCommandAvailable: true,
            rows: [], failure: nil, creators: []
        )
        let provider = ControlledProvider()
        provider.autoCatalogue = true
        provider.catalogueResponse = .catalogue(catalogue([section]))
        let model = AutomationsModel(provider: provider)
        model.setVisible(true)
        await waitUntil { model.services.count == 1 }
        model.beginCreate(service: service)
        #expect(model.editor == nil)
        #expect(model.notice != nil)
    }

    @Test func replacementCleanupKeepsBothIDsAndRetriesOriginalOnly() async {
        let service = service()
        let originalRow = row(id: "aut_original")
        let replacementRow = row(id: "aut_replacement")
        let section = OpenCodeAutomationServiceSection(
            service: service, availability: .enabled, automationCommandAvailable: true,
            rows: [originalRow], failure: nil, creators: []
        )
        let original = OpenCodeAutomationReference(service: service, automationID: originalRow.automationID)
        let replacement = OpenCodeAutomationReference(service: service, automationID: replacementRow.automationID)
        let provider = ControlledProvider()
        provider.autoCatalogue = true
        provider.catalogueResponse = .catalogue(catalogue([section]))
        provider.replacementResponse = .replacement(OpenCodeAutomationReplacementResult(
            original: original, replacement: replacement, replacementRow: replacementRow,
            outcome: .replacementCreated(originalDeletion: .refused(.unavailable)),
            originalState: .present(originalRow), replacementState: .present(replacementRow)
        ))
        provider.reconcileResponse = .replacement(OpenCodeAutomationReplacementResult(
            original: original, replacement: replacement, replacementRow: replacementRow,
            outcome: .replaced, originalState: .absent,
            replacementState: .present(replacementRow)
        ))
        let model = AutomationsModel(provider: provider)
        model.setVisible(true)
        await waitUntil { model.services.count == 1 }
        await waitUntil { provider.loadCount == 1 }

        model.beginReplace(originalRow, in: section)
        #expect(model.editor?.isReplacement == true)
        await waitUntil {
            model.folderGate(for: service, directory: originalRow.directory)?.isEnabled == true
        }
        model.editor?.confirmingReplacement = true
        model.submitEditor(replacementConfirmed: true)
        await waitUntil { provider.replacementCount == 1 }
        provider.respondReplacement()
        await waitUntil { model.editor == nil && model.notice?.cleanup != nil }
        let cleanup = model.notice?.cleanup
        #expect(cleanup?.original.automationID == "aut_original")
        #expect(cleanup?.replacement.automationID == "aut_replacement")
        #expect(cleanup?.canRetryDelete == true)

        model.retryCleanup()
        await waitUntil { provider.reconcileCount == 1 }
        provider.respondReconcile()
        await waitUntil { model.notice?.cleanup == nil }
        #expect(model.notice?.kind == .info)
        #expect(provider.createCount == 0)
        #expect(provider.reconcileCount == 1)
    }

    @Test(arguments: [false, true])
    func uncertainReplacementOffersCleanupOnlyWhenBothRowsWereVerified(serviceChanged: Bool) async {
        let service = service()
        let originalRow = row(id: "aut_original")
        let replacementRow = row(id: "aut_replacement")
        let section = OpenCodeAutomationServiceSection(
            service: service, availability: .enabled, automationCommandAvailable: true,
            rows: [originalRow], failure: nil, creators: []
        )
        let original = OpenCodeAutomationReference(service: service, automationID: originalRow.automationID)
        let replacement = OpenCodeAutomationReference(service: service, automationID: replacementRow.automationID)
        let provider = ControlledProvider()
        provider.autoCatalogue = true
        provider.catalogueResponse = .catalogue(catalogue([section]))
        provider.replacementResponse = .replacement(OpenCodeAutomationReplacementResult(
            original: original, replacement: replacement, replacementRow: replacementRow,
            outcome: serviceChanged ? .uncertain(.serviceChanged)
                : .replacementCreated(originalDeletion: .uncertain(.outcomeUnknown)),
            originalState: .present(originalRow), replacementState: .present(replacementRow)
        ))
        let model = AutomationsModel(provider: provider)
        model.setVisible(true)
        await waitUntil { model.services.count == 1 }
        await waitUntil { provider.loadCount == 1 }

        model.beginReplace(originalRow, in: section)
        await waitUntil {
            model.folderGate(for: service, directory: originalRow.directory)?.isEnabled == true
        }
        model.editor?.confirmingReplacement = true
        model.submitEditor(replacementConfirmed: true)
        await waitUntil { provider.replacementCount == 1 }
        provider.respondReplacement()
        await waitUntil { model.editor == nil && model.notice?.cleanup != nil }
        #expect(model.notice?.cleanup?.canRetryDelete == !serviceChanged)
    }

    @Test(arguments: [false, true])
    func unverifiedCleanupRetryNeverWritesAgain(serviceChanged: Bool) async {
        let service = service()
        let originalRow = row(id: "aut_original")
        let replacementRow = row(id: "aut_replacement")
        let section = OpenCodeAutomationServiceSection(
            service: service, availability: .enabled, automationCommandAvailable: true,
            rows: [originalRow], failure: nil, creators: []
        )
        let original = OpenCodeAutomationReference(service: service, automationID: originalRow.automationID)
        let replacement = OpenCodeAutomationReference(service: service, automationID: replacementRow.automationID)
        let provider = ControlledProvider()
        provider.autoCatalogue = true
        provider.catalogueResponse = .catalogue(catalogue([section]))
        provider.replacementResponse = .replacement(OpenCodeAutomationReplacementResult(
            original: original, replacement: replacement, replacementRow: replacementRow,
            outcome: .replacementCreated(originalDeletion: .refused(.unavailable)),
            originalState: .present(originalRow), replacementState: .present(replacementRow)
        ))
        provider.reconcileResponse = .replacement(OpenCodeAutomationReplacementResult(
            original: original, replacement: replacement, replacementRow: nil,
            outcome: .uncertain(serviceChanged ? .serviceChanged : .outcomeUnknown),
            originalState: serviceChanged ? .present(originalRow) : .unknown(.unavailable),
            replacementState: serviceChanged ? .present(replacementRow) : .unknown(.unavailable)
        ))
        let model = AutomationsModel(provider: provider)
        model.setVisible(true)
        await waitUntil { model.services.count == 1 }
        await waitUntil { provider.loadCount == 1 }

        model.beginReplace(originalRow, in: section)
        await waitUntil {
            model.folderGate(for: service, directory: originalRow.directory)?.isEnabled == true
        }
        model.editor?.confirmingReplacement = true
        model.submitEditor(replacementConfirmed: true)
        await waitUntil { provider.replacementCount == 1 }
        provider.respondReplacement()
        await waitUntil { model.editor == nil && model.notice?.cleanup != nil }
        #expect(model.notice?.cleanup?.canRetryDelete == true)

        model.retryCleanup()
        await waitUntil { provider.reconcileCount == 1 }
        provider.respondReconcile()
        await waitUntil { !model.cleanupRetrying }
        #expect(model.notice?.cleanup?.canRetryDelete == false)
        #expect(provider.reconcileCount == 1)
        model.retryCleanup()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(provider.reconcileCount == 1)
    }

    @Test func replacementCleanupRetryRefusalClearsUnsafeTarget() async {
        let service = service()
        let originalRow = row(id: "aut_original")
        let replacementRow = row(id: "aut_replacement")
        let section = OpenCodeAutomationServiceSection(
            service: service, availability: .enabled, automationCommandAvailable: true,
            rows: [originalRow], failure: nil, creators: []
        )
        let original = OpenCodeAutomationReference(service: service, automationID: originalRow.automationID)
        let replacement = OpenCodeAutomationReference(service: service, automationID: replacementRow.automationID)
        let provider = ControlledProvider()
        provider.autoCatalogue = true
        provider.catalogueResponse = .catalogue(catalogue([section]))
        provider.replacementResponse = .replacement(OpenCodeAutomationReplacementResult(
            original: original, replacement: replacement, replacementRow: replacementRow,
            outcome: .replacementCreated(originalDeletion: .refused(.unavailable)),
            originalState: .present(originalRow), replacementState: .present(replacementRow)
        ))
        provider.reconcileResponse = .replacement(OpenCodeAutomationReplacementResult(
            original: original, replacement: replacement, replacementRow: nil,
            outcome: .refused(.replacementMissing),
            originalState: .present(originalRow), replacementState: .absent
        ))
        let model = AutomationsModel(provider: provider)
        model.setVisible(true)
        await waitUntil { model.services.count == 1 }
        await waitUntil { provider.loadCount == 1 }

        model.beginReplace(originalRow, in: section)
        await waitUntil {
            model.folderGate(for: service, directory: originalRow.directory)?.isEnabled == true
        }
        model.editor?.confirmingReplacement = true
        model.submitEditor(replacementConfirmed: true)
        await waitUntil { provider.replacementCount == 1 }
        provider.respondReplacement()
        await waitUntil { model.editor == nil && model.notice?.cleanup != nil }
        model.retryCleanup()
        await waitUntil { provider.reconcileCount == 1 }
        provider.respondReconcile()
        await waitUntil { model.notice?.cleanup == nil }
        #expect(model.notice?.kind == .error)
        #expect(provider.reconcileCount == 1)
    }

    @Test func ambiguousCreateDoesNotRetryAndLocksTheEditor() async {
        let service = service()
        let creator = OpenCodeAutomationJump(
            serviceGeneration: service.serviceGeneration, terminalID: TerminalSessionID(),
            session: HarnessSessionID("ses_creator"), directory: service.serverDirectory
        )
        let section = OpenCodeAutomationServiceSection(
            service: service, availability: .enabled, automationCommandAvailable: true,
            rows: [], failure: nil, creators: [creator]
        )
        let provider = ControlledProvider()
        provider.autoCatalogue = true
        provider.catalogueResponse = .catalogue(catalogue([section]))
        provider.createResponse = .mutation(OpenCodeAutomationMutationResult(
            service: service, automationID: nil, row: nil, outcome: .uncertain(.outcomeUnknown)
        ))
        let model = AutomationsModel(provider: provider)
        model.setVisible(true)
        await waitUntil { model.services.count == 1 }
        await waitUntil { provider.loadCount == 1 }

        #expect(!AutomationRowPresentation.creatorCandidates(in: section).isEmpty)
        #expect(model.section(service) != nil)
        model.beginCreate(service: service)
        let editor = model.editor
        #expect(editor != nil, "\(model.notice?.message ?? "no notice")")
        editor?.scheduleKind = .every
        editor?.intervalValue = 1
        editor?.intervalUnit = .hours
        editor?.actionKind = .prompt
        editor?.actionText = "Do work"
        editor?.name = "Automation"
        await waitUntil {
            model.folderGate(for: service, directory: creator.directory)?.isEnabled == true
        }
        model.submitEditor()
        await waitUntil { provider.createCount == 1 }
        provider.respondCreate()
        await waitUntil { model.editor == nil && model.notice != nil }
        #expect(model.notice?.kind == .warning)
        #expect(model.notice?.cleanup == nil)
        #expect(provider.createCount == 1)
    }

    @Test func associatedDraftUsesTheRowOrSelectedCreatorFolder() {
        let service = service()
        let row = row(id: "aut_row")
        let section = OpenCodeAutomationServiceSection(
            service: service, availability: .enabled, automationCommandAvailable: true,
            rows: [row], failure: nil, creators: [])
        let rowDestination = AutomationDraftDestination.row(row, in: section)
        #expect(rowDestination.service == service)
        #expect(rowDestination.directory == row.directory)

        let creator = OpenCodeAutomationJump(
            serviceGeneration: service.serviceGeneration, terminalID: TerminalSessionID(),
            session: HarnessSessionID("ses_creator"), directory: "/tmp/creator-project")
        let createContext = AutomationEditorContext(
            mode: .create, service: service, original: nil, originalRow: nil,
            creators: [AutomationCreatorCandidate(id: creator.session, jump: creator)],
            seed: nil, commandAvailable: true)
        #expect(AutomationDraftDestination.editor(AutomationEditorModel(context: createContext)).directory
                == creator.directory)

        let replaceContext = AutomationEditorContext(
            mode: .replace, service: service,
            original: OpenCodeAutomationReference(service: service, automationID: row.automationID),
            originalRow: row, creators: [], seed: nil, commandAvailable: true)
        #expect(AutomationDraftDestination.editor(AutomationEditorModel(context: replaceContext)).directory
                == row.directory)
    }

    @Test func editorValidationRejectsShortIntervalsAndInvalidCron() {
        let context = AutomationEditorContext(
            mode: .create, service: service(), original: nil, originalRow: nil,
            creators: [AutomationCreatorCandidate(
                id: HarnessSessionID("ses_creator"),
                jump: OpenCodeAutomationJump(
                    serviceGeneration: UUID(), terminalID: TerminalSessionID(),
                    session: HarnessSessionID("ses_creator"), directory: "/tmp/automation-service"
                )
            )], seed: nil, commandAvailable: true
        )
        let editor = AutomationEditorModel(context: context)
        editor.name = "Automation"
        editor.actionText = "Do work"
        editor.scheduleKind = .every
        editor.intervalValue = 10
        editor.intervalUnit = .seconds
        editor.actionKind = .prompt
        #expect(editor.validation == .invalid(.intervalTooShort))
        editor.intervalValue = 1
        editor.intervalUnit = .hours
        editor.scheduleKind = .cron
        editor.cronExpression = "0 9 * *"
        #expect(editor.validation == .invalid(.invalidCron))
        editor.cronExpression = "0 9 * * 1-5"
        #expect(editor.validation != .invalid(.invalidCron))
    }
}

@MainActor
private final class ImmediateProvider: AutomationsProviding {
    let response: OpenCodeAutomationResponse
    init(response: OpenCodeAutomationResponse) { self.response = response }
    func perform(_ request: OpenCodeAutomationRequest) async -> OpenCodeAutomationResponse {
        response
    }
}

@MainActor
private final class SequencedProvider: AutomationsProviding {
    private var responses: [OpenCodeAutomationResponse]
    private(set) var count = 0
    private(set) var requests: [OpenCodeAutomationRequest] = []
    init(_ responses: [OpenCodeAutomationResponse]) { self.responses = responses }
    func perform(_ request: OpenCodeAutomationRequest) async -> OpenCodeAutomationResponse {
        count += 1
        requests.append(request)
        guard !responses.isEmpty else { return .failure(.unavailable) }
        return responses.removeFirst()
    }
}

private actor PollClock {
    private var continuations: [CheckedContinuation<Void, any Error>] = []
    private(set) var sleepCount = 0

    func sleep(_ duration: Duration) async throws {
        sleepCount += 1
        try await withCheckedThrowingContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func resume() {
        guard !continuations.isEmpty else { return }
        let continuation = continuations.removeFirst()
        continuation.resume()
    }
}

@MainActor
private final class ControlledProvider: AutomationsProviding {
    var autoCatalogue = false
    var catalogueResponse: OpenCodeAutomationResponse = .catalogue(.empty())
    var createResponse: OpenCodeAutomationResponse = .failure(.unavailable)
    var replacementResponse: OpenCodeAutomationResponse = .failure(.unavailable)
    var reconcileResponse: OpenCodeAutomationResponse = .failure(.unavailable)

    private var catalogueContinuations: [CheckedContinuation<OpenCodeAutomationResponse, Never>] = []
    private var createContinuation: CheckedContinuation<OpenCodeAutomationResponse, Never>?
    private var replacementContinuation: CheckedContinuation<OpenCodeAutomationResponse, Never>?
    private var reconcileContinuation: CheckedContinuation<OpenCodeAutomationResponse, Never>?
    private var mutationContinuation: CheckedContinuation<OpenCodeAutomationResponse, Never>?

    private(set) var loadCount = 0
    private(set) var pauseCount = 0
    private(set) var createCount = 0
    private(set) var createRequests: [OpenCodeAutomationCreateRequest] = []
    private(set) var replacementCount = 0
    private(set) var reconcileCount = 0
    private(set) var maxConcurrent = 0
    private var active = 0

    func perform(_ request: OpenCodeAutomationRequest) async -> OpenCodeAutomationResponse {
        switch request {
        case .catalogue(let scope):
            loadCount += 1
            if autoCatalogue { return scoped(catalogueResponse, scope: scope) }
            active += 1
            maxConcurrent = max(maxConcurrent, active)
            let response = await withCheckedContinuation { continuation in
                catalogueContinuations.append(continuation)
            }
            active -= 1
            return scoped(response, scope: scope)
        case .pause:
            pauseCount += 1
            return await withCheckedContinuation { mutationContinuation = $0 }
        case .create(let request):
            createCount += 1
            createRequests.append(request)
            return await withCheckedContinuation { createContinuation = $0 }
        case .replace:
            replacementCount += 1
            return await withCheckedContinuation { replacementContinuation = $0 }
        case .reconcile:
            reconcileCount += 1
            return await withCheckedContinuation { reconcileContinuation = $0 }
        case .resume, .delete, .item:
            return .failure(.unavailable)
        }
    }

    private func scoped(_ response: OpenCodeAutomationResponse, scope: OpenCodeAutomationScope) -> OpenCodeAutomationResponse {
        guard case .catalogue(let value) = response else { return response }
        return .catalogue(.init(scope: scope, hosts: value.hosts, services: value.services, observedAt: value.observedAt))
    }

    func respond(_ response: OpenCodeAutomationResponse) {
        guard !catalogueContinuations.isEmpty else { return }
        catalogueContinuations.removeFirst().resume(returning: response)
    }

    func respondMutation(_ result: OpenCodeAutomationMutationResult) {
        guard let mutationContinuation else { return }
        self.mutationContinuation = nil
        mutationContinuation.resume(returning: .mutation(result))
    }

    func respondCreate() {
        guard let createContinuation else { return }
        self.createContinuation = nil
        createContinuation.resume(returning: createResponse)
    }

    func respondReplacement() {
        guard let replacementContinuation else { return }
        self.replacementContinuation = nil
        replacementContinuation.resume(returning: replacementResponse)
    }

    func respondReconcile() {
        guard let reconcileContinuation else { return }
        self.reconcileContinuation = nil
        reconcileContinuation.resume(returning: reconcileResponse)
    }
}

private actor AutomationTestHost: TerminalHost {
    private var records: [TerminalSession] = []
    private(set) var conversationRequests: [OpenCodeConversationRequest] = []
    private(set) var pinnedRequests: [AutomationDraftDestination] = []
    private(set) var automationRequests: [OpenCodeAutomationRequest] = []
    var supportsAutomations = true
    var runtimeAvailable = true
    var automationResponse: OpenCodeAutomationResponse = .failure(.unsupportedHost)
    var refuseConversation = false
    private var runtimeGate: CheckedContinuation<Void, Never>?
    private(set) var runtimeIsWaiting = false
    var runtimeGateEnabled = false
    var owner: OpenCodeAutomationService?
    func setOwner(_ service: OpenCodeAutomationService) { owner = service }

    func setSupportsAutomations(_ value: Bool) { supportsAutomations = value }
    func setRuntimeAvailable(_ value: Bool) { runtimeAvailable = value }
    func setAutomationResponse(_ value: OpenCodeAutomationResponse) { automationResponse = value }
    func setRefuseConversation() { refuseConversation = true }
    func holdTerminalRuntime() { runtimeGateEnabled = true }
    func releaseTerminalRuntime() {
        runtimeGateEnabled = false
        runtimeGate?.resume()
        runtimeGate = nil
    }
    func runtimeInfo(for terminal: TerminalSessionID) async -> HostRuntimeInfo? {
        if runtimeGateEnabled {
            runtimeIsWaiting = true
            await withCheckedContinuation { runtimeGate = $0 }
        }
        return await runtimeInfo()
    }
    private(set) var tabOperations: [OpenCodeTabOperation] = []
    func performOpenCodeTabOperation(_ id: TerminalSessionID, attachmentID: UUID, bridgeID: UUID,
                                     layoutGeneration: UInt64, operation: OpenCodeTabOperation) async throws {
        tabOperations.append(operation)
    }

    func runtimeInfo() async -> HostRuntimeInfo? {
        guard runtimeAvailable else { return nil }
        return HostRuntimeInfo(buildIdentity: nil, hostID: owner?.hostID, generation: owner?.hostGeneration, openCodeLaunchRevision: 7,
                               openCodeConversationRevision: 1,
                               openCodeAutomationsRevision: supportsAutomations ? 1 : nil)
    }

    func openCodeAutomation(_ request: OpenCodeAutomationRequest) async -> OpenCodeAutomationResponse {
        automationRequests.append(request)
        return automationResponse
    }

    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        let session = TerminalSession(title: "Synthetic shell", workingDirectory: spec.workingDirectory,
                                      harness: .shell, process: .running)
        records.append(session)
        return session
    }

    func createConversation(_ request: OpenCodeConversationRequest) async throws -> TerminalSession {
        conversationRequests.append(request)
        return try createNativeConversation(in: request.workingDirectory)
    }

    func createPinnedAutomationDraft(in directory: String, service: OpenCodeAutomationService,
                                     operationID: UUID) async throws -> TerminalSession {
        pinnedRequests.append(.init(service: service, directory: directory))
        return try createNativeConversation(in: directory)
    }

    private func createNativeConversation(in directory: String) throws -> TerminalSession {
        if refuseConversation { throw TerminalHostError.notRunning }
        let session = TerminalSession(
            title: "Native conversation", workingDirectory: directory,
            harness: .opencode, process: .running, surface: .conversation
        )
        records.append(session)
        return session
    }

    func sessions() -> [TerminalSession] { records }
    func attach(_ id: TerminalSessionID) throws -> TerminalAttachment { throw TerminalHostError.unknownTerminal }
    func detach(_ attachmentID: UUID) {}
    func setFocus(_ attachmentID: UUID, focused: Bool) {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) {}
    func terminate(_ id: TerminalSessionID) {}
    func forget(_ id: TerminalSessionID) async throws {}
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { [] }
    func sessionUpdates() -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) {}
}

@MainActor
struct AutomationNavigationTests {
    private func fixture() throws -> (AppModel, AutomationTestHost, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("automation-nav-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let host = AutomationTestHost()
        let model = AppModel(host: host, isDemo: true,
                             preferencesStore: PreferencesStore(directory: root.appendingPathComponent("prefs")),
                             notifier: AttentionNotifier(send: { _ in }))
        return (model, host, root)
    }

    @Test(arguments: [OpenCodeAutomationAvailability.disabled, .enabled])
    func associatedDraftRequiresFreshScopedFolderAndCommand(availability: OpenCodeAutomationAvailability) async throws {
        let (model, host, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = OpenCodeAutomationService(hostID: UUID(), hostGeneration: UUID(),
            serviceGeneration: UUID(), version: "2.4.3", serverDirectory: root.path)
        await host.setRefuseConversation()
        await host.setAutomationResponse(.catalogue(.init(scope: .directory(root.path), hosts: [],
            services: [.init(service: service, availability: availability,
                             automationCommandAvailable: availability == .disabled, rows: [])], observedAt: Date())))
        await model.openAutomationDraft(in: root.path, service: service)
        #expect(await host.automationRequests == [.catalogue(.directory(root.path))])
        #expect(await host.conversationRequests.isEmpty)
        #expect(await host.pinnedRequests.isEmpty)
    }

    @Test(arguments: ["route", "tab", "bridge", "generation", "directory", "owner"])
    func exactJumpStopsWhenItsNavigationOrBridgeIsSuperseded(change: String) async throws {
        let (model, host, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var session = OpenCodeTabsPresentationTests.session()
        session.workingDirectory = root.path
        model.apply([session])
        let attachment = UUID()
        model.reportOpenCodeTabsAttachment(session.id, attachmentID: attachment)
        await model.reportControl(session.id, controlling: true, attachmentID: attachment)
        await host.holdTerminalRuntime()
        let service = OpenCodeAutomationService(hostID: UUID(), hostGeneration: UUID(),
            serviceGeneration: UUID(), version: "2.4.3", serverDirectory: root.path)
        let jump = OpenCodeAutomationJump(serviceGeneration: service.serviceGeneration, terminalID: session.id,
                                          session: .init("ses-b"), directory: root.path)
        let row = jumpRow(jump)
        let ref = OpenCodeAutomationReference(service: service, automationID: row.automationID)
        await host.setOwner(service)
        await host.setAutomationResponse(.item(row))
        let pending = Task { await model.openAutomationSession(jump, from: ref) }
        try await OpenCodeTabsPresentationTests.settle { await host.runtimeIsWaiting }
        switch change {
        case "route": model.goHome()
        case "tab": model.performOpenCodeTabOperation(session.id, operation: .select(.init("ses-a")))
        case "bridge":
            session.openCodeNativeTabs?.bridgeID = UUID()
            model.apply([session])
        case "generation":
            session.openCodeNativeTabs?.snapshot.layoutGeneration += 1
            model.apply([session])
        case "directory":
            await host.setAutomationResponse(.item(jumpRow(.init(serviceGeneration: jump.serviceGeneration,
                terminalID: jump.terminalID, session: jump.session, directory: "/tmp/changed"))))
        default:
            await host.setOwner(.init(hostID: service.hostID, hostGeneration: UUID(),
                serviceGeneration: service.serviceGeneration, version: service.version, serverDirectory: root.path))
        }
        await host.releaseTerminalRuntime()
        await pending.value
        if change == "tab" {
            try await OpenCodeTabsPresentationTests.settle { !(await host.tabOperations).isEmpty }
        }
        #expect(await host.tabOperations == (change == "tab" ? [.select(.init("ses-a"))] : []))
        #expect(model.route == (change == "route" ? .home : .session(session.id)))
    }

    @Test func draftLaunchOpensNativeConversationWithUnsentAutomationDraft() async throws {
        let (model, host, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.openAutomationDraft(in: root.path)
        let created = try #require(model.sessions.first)
        #expect(created.surface == .conversation)
        #expect(model.route == .session(created.id))
        #expect(model.conversationModel(for: created.id).draft == "/automation ")
        #expect(await host.conversationRequests.map(\.workingDirectory) == [root.path])
        #expect(await host.conversationRequests.first?.pinnedServiceGeneration == nil)
    }

    @Test func associatedDraftCarriesTheExactServiceGenerationAndFolder() async throws {
        let (model, host, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = OpenCodeAutomationService(
            hostID: UUID(), hostGeneration: UUID(), serviceGeneration: UUID(),
            version: "2.4.3", serverDirectory: "/tmp/automation-service")
        await host.setRuntimeAvailable(false) // The active peer is not authority for an associated draft.
        await host.setAutomationResponse(.catalogue(.init(scope: .directory(root.path), hosts: [],
            services: [.init(service: service, availability: .enabled, automationCommandAvailable: true, rows: [])],
            observedAt: Date())))
        await model.openAutomationDraft(in: root.path, service: service)
        let created = try #require(model.sessions.first)
        #expect(created.workingDirectory == root.path)
        #expect(await host.conversationRequests.isEmpty)
        #expect(await host.pinnedRequests == [.init(service: service, directory: root.path)])
        #expect(model.conversationModel(for: created.id).draft == "/automation ")
    }

    @Test func providerLetsTheHostReportExplicitUnsupportedAndUnavailable() async throws {
        let (model, host, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = HostAutomationsProvider(appModel: model)
        await host.setSupportsAutomations(false)
        await host.setAutomationResponse(.failure(.unsupportedHost))
        #expect(await provider.perform(.catalogue(.all)) == .failure(.unsupportedHost))
        #expect(await host.automationRequests == [.catalogue(.all)])

        await host.setRuntimeAvailable(false)
        await host.setAutomationResponse(.failure(.unavailable))
        #expect(await provider.perform(.catalogue(.all)) == .failure(.unavailable))
        #expect(await host.automationRequests == [.catalogue(.all), .catalogue(.all)])
    }

    @Test func providerKeepsHealthyDrainingGroupsWhenTheActiveRuntimeIsUnavailable() async throws {
        let (model, host, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = OpenCodeAutomationService(
            hostID: UUID(), hostGeneration: UUID(), serviceGeneration: UUID(),
            version: "2.4.3", serverDirectory: "/tmp/automation-service")
        let drainingRow = OpenCodeAutomationRow(
            automationID: "aut_draining", name: "Draining", projectID: "prj_test",
            creator: HarnessSessionID("ses_creator"), directory: "/tmp/automation-service/project",
            trigger: .every(every: "1 hour", timeZone: "UTC"), timeZone: "UTC",
            action: .prompt(text: "Review", target: .unknown), expiresAt: nil, status: .active,
            nextDueAt: nil, runCount: 0, lastRunAt: nil, lastOutcome: nil, lastOutput: nil,
            createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1)
        )
        let draining = OpenCodeAutomationServiceSection(
            service: service, availability: .enabled, automationCommandAvailable: true,
            rows: [drainingRow], failure: nil, creators: [])
        await host.setRuntimeAvailable(false)
        await host.setAutomationResponse(.catalogue(OpenCodeAutomationCatalogue(
            scope: .all,
            hosts: [OpenCodeAutomationHostStatus(
                host: OpenCodeAutomationHost(hostID: service.hostID,
                                             hostGeneration: service.hostGeneration),
                supported: true)],
            services: [draining], observedAt: Date())))
        let provider = HostAutomationsProvider(appModel: model)
        let response = await provider.perform(.catalogue(.all))
        guard case .catalogue(let received) = response else {
            Issue.record("expected the draining catalogue, got \(response)")
            return
        }
        #expect(received.services.map(\.service.serviceGeneration)
                == [draining.service.serviceGeneration])
        #expect(received.services.first?.rows.map(\.automationID) == ["aut_draining"])
    }

    @Test func openingAutomationsDoesNotChangeTheMainSelection() throws {
        let (model, _, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = TerminalSession(title: "Main", workingDirectory: root.path, harness: .shell)
        model.apply([session])
        model.open(session.id)
        var opened = 0
        model.openAutomationsWindow = { opened += 1 }
        model.openAutomations()
        #expect(opened == 1)
        #expect(model.route == .session(session.id))
    }

    @Test func jumpRejectsMissingOrStaleTabsAndSelectsTheExactVerifiedTab() async throws {
        let (model, host, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var session = OpenCodeTabsPresentationTests.session()
        let service = OpenCodeAutomationService(hostID: UUID(), hostGeneration: UUID(),
            serviceGeneration: UUID(), version: "2.4.3", serverDirectory: "/tmp")
        let exact = OpenCodeAutomationJump(serviceGeneration: service.serviceGeneration,
            terminalID: session.id, session: .init("ses-b"), directory: "/tmp")
        let row = jumpRow(exact)
        let ref = OpenCodeAutomationReference(service: service, automationID: row.automationID)
        await host.setOwner(service)
        await host.setAutomationResponse(.item(row))
        let bridge = session.openCodeNativeTabs!.bridgeID
        session.openCodeAttention = .init(
            bridgeID: bridge, scopeGeneration: 1, complete: true, navigationAvailable: true,
            targets: [.init(key: .init(bridgeID: bridge, kind: .permission, requestID: "pending",
                                      sessionID: .init("ses-a")),
                            rootSessionID: .init("ses-a"), firstObservedAt: Date(),
                            admissionOrder: 1)])
        model.apply([session])
        model.goHome()
        let attachment = UUID()
        model.reportOpenCodeTabsAttachment(session.id, attachmentID: attachment)
        await model.reportControl(session.id, controlling: true, attachmentID: attachment)

        await model.openAutomationSession(OpenCodeAutomationJump(
            serviceGeneration: service.serviceGeneration, terminalID: TerminalSessionID(),
            session: .init("ses-a"), directory: "/tmp"), from: ref)
        #expect(model.route == .home)
        #expect(await host.tabOperations.isEmpty)

        await model.openAutomationSession(OpenCodeAutomationJump(
            serviceGeneration: service.serviceGeneration, terminalID: session.id,
            session: .init("ses_missing"), directory: "/tmp"), from: ref)
        #expect(model.route == .home)
        #expect(await host.tabOperations.isEmpty)

        await model.openAutomationSession(exact, from: ref)
        try await OpenCodeTabsPresentationTests.settle { await host.tabOperations.count == 1 }
        #expect(model.route == .session(session.id))
        #expect(await host.tabOperations == [.select(.init("ses-b"))])
    }

    private func jumpRow(_ jump: OpenCodeAutomationJump) -> OpenCodeAutomationRow {
        .init(automationID: "aut_jump", name: "Jump", projectID: "prj_test", creator: jump.session,
              directory: jump.directory, trigger: .every(every: "1 hour", timeZone: "UTC"), timeZone: "UTC",
              action: .prompt(text: "Review", target: .unknown), expiresAt: nil, status: .active,
              nextDueAt: nil, runCount: 0, lastRunAt: nil, lastOutcome: nil, lastOutput: nil,
              createdAt: Date(), updatedAt: Date(), creatorJump: jump)
    }
}
#endif
