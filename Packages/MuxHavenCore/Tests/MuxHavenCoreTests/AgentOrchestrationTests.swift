import Foundation
import Testing
import MuxHavenCore

@Suite("Agent orchestration values")
struct AgentOrchestrationTests {
    private let parent = SessionRecordID(UUID(uuidString: "11111111-1111-4111-8111-111111111111")!)
    private let child = SessionRecordID(UUID(uuidString: "22222222-2222-4222-8222-222222222222")!)
    private let terminal = TerminalSessionID(UUID(uuidString: "33333333-3333-4333-8333-333333333333")!)
    private let observed = Date(timeIntervalSinceReferenceDate: 1_234.5)

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    @Test func mainLaunchRequestDefaultsToNoPrompt() {
        let request = AgentMainLaunchRequest(workingDirectory: "/tmp/project")
        #expect(request.firstPrompt == nil)
        #expect(request.workingDirectory == "/tmp/project")
    }

    @Test func everyCommandRoundTrips() throws {
        let commands: [AgentCommand] = [
            .spawn(directory: "/tmp/child", task: "fix the tests"),
            .send(child: child, text: "continue"),
            .answer(child: child, requestID: "req-1", values: [
                "choice": .choices(["a", "b"]),
                "note": .text("exact"),
                "confirm": .bool(true),
            ]),
            .permit(child: child, requestID: "req-2", decision: .allow),
            .stop(child: child),
            .list,
            .status(child: child),
            .wait(timeoutMilliseconds: 2_500),
            .acknowledgeEvent(eventID: UUID(uuidString: "44444444-4444-4444-8444-444444444444")!,
                              claimID: UUID(uuidString: "55555555-5555-4555-8555-555555555555")!),
            .notifyUser(message: "The child needs a decision"),
        ]
        for command in commands {
            #expect(try roundTrip(command) == command)
        }
    }

    @Test func permissionDecisionsUseStableWireValues() {
        #expect(AgentPermissionDecision.allow.rawValue == "allow")
        #expect(AgentPermissionDecision.reject.rawValue == "reject")
    }

    @Test func everyEventKindRoundTripsWithClaimIdentity() throws {
        let result = AgentTurnResult(status: .completed, session: HarnessSessionID("ses-1"),
                                     outcome: "done", finishedAt: observed, duration: .seconds(2))
        for kind in [AgentOrchestrationEvent.Kind.waiting, .permission, .completed, .failed, .attention] {
            let event = AgentOrchestrationEvent(id: UUID(), claimID: kind == .waiting ? nil : UUID(),
                                   childID: child, kind: kind, observedAt: observed,
                                   detail: "detail", requestID: kind == .permission ? "req-1" : nil,
                                   result: result)
            #expect(try roundTrip(event) == event)
            #expect(event.id == (try roundTrip(event)).id)
        }
    }

    @Test func childStatusCarriesAllSuppliedFieldsAndBoundedLists() throws {
        let turn = AgentTurnResult(status: .failed, session: HarnessSessionID("ses-2"),
                                   outcome: "tests failed", finishedAt: observed, duration: nil)
        let status = AgentChildStatus(
            parentID: parent, childID: child, terminalID: terminal,
            title: "Child", activity: .waitingForInput, lastTurnResult: turn,
            isActive: true, isUserControlled: true, pendingApprovalID: "req-3",
            latestUpdate: "Waiting for permission", recentMessages: ["one", "two"],
            pendingRequestDescriptions: ["allow read"], changedFiles: ["Sources/A.swift"])
        let decoded = try roundTrip(status)
        #expect(decoded == status)
        #expect(decoded.parentID == parent)
        #expect(decoded.terminalID == terminal)
        #expect(decoded.activity == .waitingForInput)
        #expect(decoded.lastTurnResult == turn)
        #expect(decoded.isActive)
        #expect(decoded.isUserControlled)
        #expect(decoded.changedFiles == ["Sources/A.swift"])
    }

    @Test func childStatusDefaultsKeepOptionalEvidenceEmpty() {
        let status = AgentChildStatus(parentID: parent, childID: child, title: "Child")
        #expect(status.terminalID == nil)
        #expect(status.activity == nil)
        #expect(status.lastTurnResult == nil)
        #expect(!status.isActive)
        #expect(!status.isUserControlled)
        #expect(status.pendingApprovalID == nil)
        #expect(status.latestUpdate == nil)
        #expect(status.recentMessages.isEmpty)
        #expect(status.pendingRequestDescriptions.isEmpty)
        #expect(status.changedFiles.isEmpty)
    }

    @Test func noticesRoundTripAllKinds() throws {
        for kind in [AgentNotice.Kind.userRequested, .approvalRequired, .unhandledFailure] {
            let notice = AgentNotice(parentID: parent, childID: child, kind: kind,
                                     message: "message", requestID: "req-4", createdAt: observed)
            #expect(try roundTrip(notice) == notice)
        }
    }

    @Test func everyUIRequestRoundTrips() throws {
        let requests: [AgentUIRequest] = [
            .snapshot,
            .returnControl(child: child),
            .acknowledgeNotice(id: UUID(uuidString: "66666666-6666-4666-8666-666666666666")!),
        ]
        for request in requests {
            #expect(try roundTrip(request) == request)
        }
    }

    @Test func familySnapshotRoundTripsAndDefaultsEmpty() throws {
        let childStatus = AgentChildStatus(parentID: parent, childID: child, title: "Child")
        let notice = AgentNotice(parentID: parent, kind: .userRequested, message: "note", createdAt: observed)
        let snapshot = AgentFamilySnapshot(mainIDs: [parent], children: [childStatus], notices: [notice])
        #expect(try roundTrip(snapshot) == snapshot)
        #expect(AgentFamilySnapshot() == AgentFamilySnapshot(mainIDs: [], children: [], notices: []))
    }

    @Test func everyReplyRoundTrips() throws {
        let childStatus = AgentChildStatus(parentID: parent, childID: child, title: "Child")
        let event = AgentOrchestrationEvent(id: UUID(), childID: child, kind: .completed, observedAt: observed)
        let replies: [AgentCommandReply] = [
            .spawned(child), .accepted, .children([childStatus]), .status(childStatus),
            .event(event), .timedOut,
        ]
        for reply in replies {
            #expect(try roundTrip(reply) == reply)
        }
    }

    @Test func orchestrationErrorsStayTypedAndPresentable() {
        let errors: [AgentOrchestrationError] = [
            .unsupported, .invalidCredential, .notOwned, .userInControl,
            .approvalRequired, .invalidRequest, .unavailable,
        ]
        for error in errors {
            #expect(error.rawValue.isEmpty == false)
            #expect((error.errorDescription ?? "").isEmpty == false)
            #expect((try? roundTrip(error)) == error)
        }
    }
}
