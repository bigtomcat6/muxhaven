import Foundation
import Testing
@testable import MuxHavenCore

@Suite("OpenCode automation contracts")
struct OpenCodeAutomationTests {
    private func service(_ generation: UUID = UUID(), version: String = "2.4.3") -> OpenCodeAutomationService {
        OpenCodeAutomationService(hostID: UUID(), hostGeneration: UUID(),
                                  serviceGeneration: generation, version: version,
                                  serverDirectory: "/Users/synthetic")
    }

    private func row(
        id: String = "aut_one",
        status: OpenCodeAutomationStatus = .active,
        trigger: OpenCodeAutomationTrigger = .every(every: "1 hour", timeZone: "Australia/Sydney"),
        action: OpenCodeAutomationAction = .prompt(text: "Review the build",
                                                   target: .session(HarnessSessionID("ses_one"))),
        creator: HarnessSessionID? = HarnessSessionID("ses_creator"),
        expiresAt: Date? = nil
    ) -> OpenCodeAutomationRow {
        OpenCodeAutomationRow(
            automationID: id, name: "Build check", projectID: "prj_test", creator: creator,
            directory: "/Users/synthetic/project", trigger: trigger, timeZone: "Australia/Sydney",
            action: action, expiresAt: expiresAt, status: status, nextDueAt: Date(timeIntervalSince1970: 1),
            runCount: 3, lastRunAt: Date(timeIntervalSince1970: 2), lastOutcome: .fired,
            lastOutput: "output", createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 2))
    }

    @Test func admissionIsTheWholeStable24LineOnly() {
        for admitted in ["2.4.0", "2.4.2", "2.4.3", "2.4.99"] {
            #expect(OpenCodeAutomationCompatibility.supports(admitted), "\(admitted)")
        }
        for rejected in ["2.2.5", "2.3.9", "2.5.0", "2.4", "v2.4.3",
                         "2.4.3-beta", "2.4.3+build", "2.04.3", " 2.4.3", nil] {
            #expect(!OpenCodeAutomationCompatibility.supports(rejected),
                    "\(String(describing: rejected))")
        }
        #expect(!service(version: "2.3.2").supportsAutomations)
        #expect(service(version: "2.4.3").supportsAutomations)
    }

    @Test func serviceReferenceKeysEveryRowByHostAndGeneration() {
        let first = service()
        let second = OpenCodeAutomationService(hostID: first.hostID,
                                               hostGeneration: first.hostGeneration,
                                               serviceGeneration: UUID(),
                                               version: first.version,
                                               serverDirectory: first.serverDirectory)
        let left = OpenCodeAutomationReference(service: first, automationID: "aut_same")
        let right = OpenCodeAutomationReference(service: second, automationID: "aut_same")
        #expect(left != right)
        #expect(left.id != right.id)
        #expect(left.host.hostID == first.hostID)
        #expect(left.host.hostGeneration == first.hostGeneration)
    }

    @Test func lifecycleStatusAndOutcomeRemainSeparateAndAnOutcomeMayBeMissing() throws {
        var missing = row()
        missing.lastOutcome = nil
        #expect(missing.status == .active)
        #expect(missing.lastOutcome == nil)

        let encoded = try JSONEncoder().encode(missing)
        let decoded = try JSONDecoder().decode(OpenCodeAutomationRow.self, from: encoded)
        #expect(decoded.status == .active)
        #expect(decoded.lastOutcome == nil)
        #expect(decoded.creator == HarnessSessionID("ses_creator"))
        #expect(decoded.recipient == HarnessSessionID("ses_one"))
    }

    @Test func unknownProviderValuesRemainTypedAndRoundTrip() throws {
        let unknownTrigger = try JSONDecoder().decode(
            OpenCodeAutomationTrigger.self,
            from: Data(#"{"type":"future","tz":"UTC"}"#.utf8))
        #expect(unknownTrigger == .unknown(type: "future"))

        let unknownAction = try JSONDecoder().decode(
            OpenCodeAutomationAction.self,
            from: Data(#"{"type":"future","payload":"kept out"}"#.utf8))
        #expect(unknownAction == .unknown(type: "future"))

        let status = try JSONDecoder().decode(OpenCodeAutomationStatus.self,
                                              from: Data(#""future""#.utf8))
        #expect(status == .unknown("future"))
        #expect(status.rawValue == "future")

        let outcome = try JSONDecoder().decode(OpenCodeAutomationOutcome.self,
                                               from: Data(#""future""#.utf8))
        #expect(outcome == .unknown("future"))

        let encoded = try JSONEncoder().encode(unknownTrigger)
        let decoded = try JSONDecoder().decode(OpenCodeAutomationTrigger.self, from: encoded)
        #expect(decoded == unknownTrigger)
    }

    @Test func triggerAndActionUseThePinnedTaggedShape() throws {
        let every = OpenCodeAutomationTrigger.every(every: "90 seconds", timeZone: "UTC")
        let object = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(every)) as? [String: Any])
        #expect(Set(object.keys) == ["type", "every", "tz"])
        #expect(object["type"] as? String == "every")

        let prompt = OpenCodeAutomationAction.prompt(
            text: "Do work", target: .session(HarnessSessionID("ses_one")))
        let promptObject = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(prompt)) as? [String: Any])
        #expect(Set(promptObject.keys) == ["type", "prompt", "to"])
        let target = try #require(promptObject["to"] as? [String: Any])
        #expect(target["session"] as? String == "ses_one")

        let event = OpenCodeAutomationTrigger.event(
            server: "mcp", event: "push", arguments: .object(["branch": .string("main")]))
        #expect(try JSONDecoder().decode(
            OpenCodeAutomationTrigger.self, from: JSONEncoder().encode(event)) == event)

        let large = OpenCodeAutomationJSON.number(
            Decimal(string: "12345678901234567890.125")!)
        let encodedLarge = try JSONEncoder().encode(large)
        #expect(try JSONDecoder().decode(
            OpenCodeAutomationJSON.self, from: encodedLarge) == large)
        #expect(String(data: encodedLarge, encoding: .utf8)
            == "12345678901234567890.125")
    }

    @Test func shellExitOnlyParsesTheExactFirstLine() {
        var fired = row(trigger: .cron(cron: "0 9 * * 1-5", timeZone: "UTC"),
                        action: .shell(command: "make"))
        fired.lastOutput = "Exit code: 2\nbuild failed\nExit code: 0"
        #expect(fired.shellOutput == OpenCodeAutomationShellOutput(exit: .code(2),
                                                                  output: "build failed\nExit code: 0"))

        fired.lastOutput = "Exit code: unknown\nno status"
        #expect(fired.shellOutput == OpenCodeAutomationShellOutput(exit: .unknown,
                                                                  output: "no status"))

        fired.lastOutput = "Exit code: 0\r\nsecond"
        #expect(fired.shellOutput?.exit == .code(0))
        #expect(fired.shellOutput?.output == "second")

        fired.lastOutput = "prefix\nExit code: 0"
        #expect(fired.shellOutput == OpenCodeAutomationShellOutput(exit: .unavailable,
                                                                  output: "prefix\nExit code: 0"))

        var prompt = row()
        prompt.lastOutput = "Exit code: 0\nnot a shell action"
        #expect(prompt.shellOutput == nil)
    }

    @Test func replacementEligibilityNeverReactivatesOrEditsShell() {
        let now = Date(timeIntervalSince1970: 100)
        #expect(row().replacementEligibility(now: now) == .eligible)
        #expect(row(status: .paused).replacementEligibility(now: now) == .ineligible(.inactive))
        #expect(row(status: .done).replacementEligibility(now: now) == .ineligible(.inactive))
        #expect(row(status: .unknown("future")).replacementEligibility(now: now) == .ineligible(.inactive))
        #expect(row(action: .shell(command: "true")).replacementEligibility(now: now)
                == .ineligible(.shellAction))
        #expect(row(trigger: .event(server: "mcp", event: "push", arguments: nil))
            .replacementEligibility(now: now) == .ineligible(.eventTrigger))
        #expect(row(trigger: .unknown(type: "future")).replacementEligibility(now: now)
                == .ineligible(.unknownTrigger))
        #expect(row(action: .unknown(type: "future")).replacementEligibility(now: now)
                == .ineligible(.unknownAction))
        #expect(row(action: .code(source: "return", arguments: nil), creator: nil)
            .replacementEligibility(now: now) == .ineligible(.missingCreator))
        #expect(row(action: .prompt(text: "go", target: .subagent("review")), creator: nil)
            .replacementEligibility(now: now) == .ineligible(.missingCreator))
        #expect(row(expiresAt: Date(timeIntervalSince1970: 50)).replacementEligibility(now: now)
                == .ineligible(.expired))
    }

    @Test func sectionsGroupByTypedStatusAndRetainUnknownRows() {
        let section = OpenCodeAutomationServiceSection(
            service: service(), availability: .enabled,
            rows: [row(id: "aut_active"), row(id: "aut_paused", status: .paused),
                   row(id: "aut_done", status: .done),
                   row(id: "aut_unknown", status: .unknown("future"))],
            failure: nil)
        #expect(section.groups.map(\.status) == [.active, .paused, .done, .unknown])
        #expect(section.groups.map { $0.rows.map(\.automationID) }
                == [["aut_active"], ["aut_paused"], ["aut_done"], ["aut_unknown"]])
    }

    @Test func sectionCarriesExplicitHostCreatorsWithoutRowsAndRoundTrips() throws {
        let service = service()
        let jump = OpenCodeAutomationJump(
            serviceGeneration: service.serviceGeneration,
            terminalID: TerminalSessionID(), session: HarnessSessionID("ses_creator"),
            directory: "/work/project")
        let section = OpenCodeAutomationServiceSection(
            service: service, availability: .enabled, rows: [], failure: nil,
            creators: [jump])
        #expect(section.rows.isEmpty)
        #expect(section.creators == [jump])
        let decoded = try JSONDecoder().decode(
            OpenCodeAutomationServiceSection.self, from: JSONEncoder().encode(section))
        #expect(decoded == section)
    }

    @Test func capabilityIsTheExactAdvertisedAutomationRevision() {
        #expect(HostRuntimeInfo.currentOpenCodeAutomationsRevision == 1)
        #expect(!HostRuntimeInfo(buildIdentity: nil).supportsOpenCodeAutomations)
        #expect(HostRuntimeInfo(buildIdentity: nil, openCodeAutomationsRevision: 1)
            .supportsOpenCodeAutomations)
        #expect(!HostRuntimeInfo(buildIdentity: nil, openCodeAutomationsRevision: 2)
            .supportsOpenCodeAutomations)
    }
}
