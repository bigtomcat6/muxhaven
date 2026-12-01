import Foundation
import Testing
@testable import MuxHavenCore

/// The source-end receipt describes the surface that actually executed, not the
/// restoration selected for the target. These tests keep the two independent.
struct HostSourceEndReceiptExecutionTests {
    private func terminal() -> HostedTerminalReference {
        HostedTerminalReference(
            host: HostReference(hostID: UUID(), generation: UUID()),
            terminalID: TerminalSessionID())
    }

    private func conversationRestoration() throws -> HostRestoration {
        var launch = OpenCodeLaunchContext(workingDirectory: "/tmp/project",
                                           home: "/tmp/home")
        launch.profile = .v2_1_4
        launch.reportedVersion = "2.2.5"
        return .openCodeConversation(try HostConversationRestoration(
            launch: launch, configuration: nil, tabs: [], selected: nil))
    }

    private func makeStop(recordID: SessionRecordID,
                          terminal: HostedTerminalReference,
                          allocationID: UUID = UUID(),
                          operationID: UUID? = nil,
                          purpose: HostConversationStopPurpose) throws
        -> HostConversationStopReceipt {
        let ticket = OpenCodeServiceTicket(
            hostGeneration: terminal.host.generation,
            serviceGeneration: UUID(),
            leaseID: UUID(),
            launch: OpenCodeServiceLaunch(terminalID: terminal.terminalID, bridgeID: UUID()))
        let identity = HostConversationStopIdentity(
            recordID: recordID, allocationID: allocationID,
            operationID: operationID ?? (purpose == .upgrade ? UUID() : allocationID),
            terminal: terminal, ticket: ticket, purpose: purpose)
        return try HostConversationStopReceipt(
            identity: identity, actionAdmissionClosed: true,
            ownedWorkQuiesced: true, callbacksFenced: true)
    }

    private func makeReceipt(destination: HostRestoration,
                             sourceSurface: OpenCodeSurface?,
                             stop: HostConversationStopReceipt?,
                             recordID: SessionRecordID = SessionRecordID(),
                             terminal: HostedTerminalReference? = nil,
                             operationID: UUID = UUID()) -> HostSourceEndReceipt {
        let terminal = terminal ?? self.terminal()
        return HostSourceEndReceipt(
            operationID: operationID, source: terminal,
            context: HostRecreateContext(recordID: recordID, metadata: SessionMetadata(),
                                         restoration: destination, sourceRevision: 1),
            conversationStop: stop, sourceSurface: sourceSurface)
    }

    @Test func conversationReceiptSupportsShellAndFreshDestinations() throws {
        let recordID = SessionRecordID(), operationID = UUID()
        let terminal = terminal()
        let stop = try makeStop(recordID: recordID, terminal: terminal,
                                operationID: operationID, purpose: .upgrade)
        let destinations: [HostRestoration] = [
            .shell(directory: "/tmp/project"),
            .freshHarness(.codexCLI, directory: "/tmp/project", configuration: nil),
            try conversationRestoration(),
        ]
        for destination in destinations {
            let receipt = makeReceipt(destination: destination, sourceSurface: .conversation,
                                      stop: stop, recordID: recordID, terminal: terminal,
                                      operationID: operationID)
            try receipt.validateExecutionKind()
        }
    }

    @Test func alreadyEndedConversationUsesItsHistoricalStopWithoutRelabeling() throws {
        let recordID = SessionRecordID()
        let terminal = terminal()
        let userEnd = try makeStop(recordID: recordID, terminal: terminal, purpose: .userEnd)
        let maintenance = try makeStop(recordID: recordID, terminal: terminal,
                                       purpose: .maintenance)
        for stop in [userEnd, maintenance] {
            let receipt = makeReceipt(destination: .shell(directory: "/tmp/project"),
                                      sourceSurface: .conversation, stop: stop,
                                      recordID: recordID, terminal: terminal)
            try receipt.validateExecutionKind()
        }
    }

    @Test func conversationReceiptRejectsAbsentOrForeignStopEvidence() throws {
        let recordID = SessionRecordID()
        let terminal = terminal()
        let absent = makeReceipt(destination: .shell(directory: "/tmp/project"),
                                 sourceSurface: .conversation, stop: nil,
                                 recordID: recordID, terminal: terminal)
        #expect(throws: HostLifecycleIssue.sourceEndUnconfirmed) {
            try absent.validateExecutionKind()
        }

        let foreignRecord = try makeStop(recordID: SessionRecordID(), terminal: terminal,
                                         purpose: .upgrade)
        let foreignRecordReceipt = makeReceipt(destination: .shell(directory: "/tmp/project"),
                                               sourceSurface: .conversation, stop: foreignRecord,
                                               recordID: recordID, terminal: terminal)
        #expect(throws: HostLifecycleIssue.sourceEndUnconfirmed) {
            try foreignRecordReceipt.validateExecutionKind()
        }

        let foreignTerminalStop = try makeStop(recordID: recordID, terminal: self.terminal(),
                                               purpose: .upgrade)
        let foreignTerminalReceipt = makeReceipt(destination: .shell(directory: "/tmp/project"),
                                                 sourceSurface: .conversation,
                                                 stop: foreignTerminalStop,
                                                 recordID: recordID, terminal: terminal)
        #expect(throws: HostLifecycleIssue.sourceEndUnconfirmed) {
            try foreignTerminalReceipt.validateExecutionKind()
        }

        let wrongEffectStop = try makeStop(recordID: recordID, terminal: terminal,
                                           purpose: .upgrade)
        let wrongEffectReceipt = makeReceipt(destination: .shell(directory: "/tmp/project"),
                                            sourceSurface: .conversation,
                                            stop: wrongEffectStop,
                                            recordID: recordID, terminal: terminal,
                                            operationID: UUID())
        #expect(throws: HostLifecycleIssue.wrongOwner) {
            try wrongEffectReceipt.validateExecutionKind()
        }

        let replacement = try makeStop(recordID: recordID, terminal: terminal,
                                       purpose: .replacementRelease)
        let replacementReceipt = makeReceipt(destination: .shell(directory: "/tmp/project"),
                                             sourceSurface: .conversation, stop: replacement,
                                             recordID: recordID, terminal: terminal)
        #expect(throws: HostLifecycleIssue.wrongOwner) {
            try replacementReceipt.validateExecutionKind()
        }
    }

    @Test func tuiReceiptRejectsConversationStopEvidence() throws {
        let recordID = SessionRecordID()
        let terminal = terminal()
        let stop = try makeStop(recordID: recordID, terminal: terminal, purpose: .upgrade)
        let receipt = makeReceipt(destination: .shell(directory: "/tmp/project"),
                                  sourceSurface: .tui, stop: stop,
                                  recordID: recordID, terminal: terminal)
        #expect(throws: HostLifecycleIssue.wrongOwner) {
            try receipt.validateExecutionKind()
        }
        let pty = makeReceipt(destination: try conversationRestoration(),
                              sourceSurface: .tui, stop: nil,
                              recordID: recordID, terminal: terminal)
        try pty.validateExecutionKind()
    }

    @Test func legacyReceiptRetainsItsDestinationSelectedShape() throws {
        let recordID = SessionRecordID()
        let terminal = terminal()
        let operationID = UUID()
        let stop = try makeStop(recordID: recordID, terminal: terminal,
                                operationID: operationID, purpose: .upgrade)
        let legacyNative = makeReceipt(destination: try conversationRestoration(),
                                       sourceSurface: nil, stop: stop,
                                       recordID: recordID, terminal: terminal,
                                       operationID: operationID)
        try legacyNative.validateExecutionKind()
        #expect(legacyNative.executionSurface == .conversation)

        let legacyPTY = makeReceipt(destination: .shell(directory: "/tmp/project"),
                                    sourceSurface: nil, stop: nil,
                                    recordID: recordID, terminal: terminal)
        try legacyPTY.validateExecutionKind()
        #expect(legacyPTY.executionSurface == .tui)

        let encoded = try JSONEncoder().encode(legacyPTY)
        #expect(try JSONDecoder().decode(HostSourceEndReceipt.self, from: encoded) == legacyPTY)
    }

    @Test func legacyNativeReceiptWithoutStopIsRejected() throws {
        let recordID = SessionRecordID()
        let receipt = makeReceipt(destination: try conversationRestoration(),
                                  sourceSurface: nil, stop: nil,
                                  recordID: recordID, terminal: terminal())
        #expect(throws: HostLifecycleIssue.sourceEndUnconfirmed) {
            try receipt.validateExecutionKind()
        }
    }
}
