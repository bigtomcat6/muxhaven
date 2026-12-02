#if os(macOS)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenMac

struct TerminalPresentationStatusTests {
    private let attempt = UUID()
    private let terminalID = TerminalSessionID()

    @Test func attachProgressesThroughWaitingToSynchronized() {
        var state = TerminalPresentationState(attempt: attempt, process: .running)
        #expect(state.status == .idle)

        state.attaching()
        #expect(state.status == .attaching)

        state.attached()
        #expect(state.status == .awaitingFirstOutput)
        #expect(state.firstByteCount == nil)

        let first = state.receivedFirstBytes(count: 64)
        #expect(first)
        #expect(state.status == .synchronized)
        #expect(state.firstByteCount == 64)
        let later = state.receivedFirstBytes(count: 8)
        #expect(!later, "Later output is not a second first-byte event")
        #expect(state.firstByteCount == 64)
    }

    @Test func zeroLengthPresentationDoesNotMeanTheScreenArrived() {
        var state = TerminalPresentationState(attempt: attempt, process: .running)
        state.attaching(); state.attached()
        let first = state.receivedFirstBytes(count: 0)
        #expect(!first)
        #expect(state.status == .awaitingFirstOutput)
        #expect(state.firstByteCount == nil)
    }

    @Test func endedCatalogueStateStillWaitsForAHostScreenReplay() {
        var state = TerminalPresentationState(attempt: attempt, process: .exited(code: 0))
        state.attaching()
        #expect(state.status == .attaching, "Attach outcome is not known yet")
        state.attached()
        #expect(state.status == .awaitingFirstOutput,
                "Attach success only promises a snapshot; it does not prove one will never arrive")
        #expect(state.firstByteCount == nil)

        state.receivedFirstBytes(count: 8)
        #expect(state.status == .synchronized, "A replayed screen wins over the ended catalogue state")
    }

    @Test func unavailableProcessIsAbsenceOfEvidenceNotExit() {
        #expect(!TerminalPresentationState.isEnded(.unavailable))

        var state = TerminalPresentationState(attempt: attempt, process: .unavailable)
        state.attaching(); state.attached()
        #expect(state.status == .awaitingFirstOutput)
    }

    @Test func exitObservedBeforeFirstBytesStaysWaiting() {
        var state = TerminalPresentationState(attempt: attempt, process: .running)
        state.attaching(); state.attached()
        state.updateProcess(.exited(code: 1))
        #expect(state.status == .awaitingFirstOutput,
                "A catalogue exit cannot prove that the Host retained no screen")
        state.receivedFirstBytes(count: 4)
        #expect(state.status == .synchronized)
    }

    @Test func endedProcessStatesAreDistinctFromUnavailable() {
        #expect(TerminalPresentationState.isEnded(.exited(code: 0)))
        #expect(TerminalPresentationState.isEnded(.failedToStart(reason: "missing")))
        #expect(TerminalPresentationState.isEnded(.interrupted))
        #expect(!TerminalPresentationState.isEnded(.starting))
        #expect(!TerminalPresentationState.isEnded(.running))
        #expect(!TerminalPresentationState.isEnded(.terminating))
        #expect(!TerminalPresentationState.isEnded(.unavailable))
    }

    @Test func exitAfterAScreenDoesNotHideTheRetainedPresentation() {
        var state = TerminalPresentationState(attempt: attempt, process: .running)
        state.attaching(); state.attached(); state.receivedFirstBytes(count: 12)
        state.updateProcess(.exited(code: 0))
        #expect(state.status == .synchronized)
    }

    @Test func attachFailureIsReportedEvenWhenTheProcessAlreadyEnded() {
        var state = TerminalPresentationState(attempt: attempt, process: .exited(code: nil))
        state.attaching(); state.failed()
        #expect(state.status == .connectionFailure)
    }

    @Test func lostSynchronizationWaitsForAReplacementSnapshotOnTheOpenStream() {
        var state = TerminalPresentationState(attempt: attempt, process: .running)
        state.attaching(); state.attached(); state.receivedFirstBytes(count: 10)
        state.attachmentLost()
        #expect(state.status == .awaitingFirstOutput,
                "The stream remains connected, so wait for another snapshot without claiming it closed")
        state.receivedFirstBytes(count: 12)
        #expect(state.status == .synchronized)
    }

    @Test func closedStreamIsDisconnectedRatherThanAConnectedWait() {
        var state = TerminalPresentationState(attempt: attempt, process: .running)
        state.attaching(); state.attached()
        #expect(state.status == .awaitingFirstOutput)

        state.connectionClosed()
        #expect(state.status == .disconnected,
                "A silent, still-attached terminal is different from an ended update stream")
        #expect(state.status.keepsRendererMounted)

        var synchronized = TerminalPresentationState(attempt: attempt, process: .running)
        synchronized.attaching(); synchronized.attached(); synchronized.receivedFirstBytes(count: 4)
        synchronized.connectionClosed()
        #expect(synchronized.status == .disconnected,
                "A retained screen does not keep a closed stream connected")
        #expect(synchronized.status.keepsRendererMounted,
                "Closing an attached stream must not discard the displayed screen")
        #expect(!TerminalPresentationStatus.connectionFailure.keepsRendererMounted)
    }

    @Test(arguments: [TerminalPresentationStatus.connectionFailure, .disconnected])
    func reconnectIsOfferedOnlyForLiveProcesses(status: TerminalPresentationStatus) {
        #expect(status.offersReconnect(for: .starting))
        #expect(status.offersReconnect(for: .running))
        #expect(status.offersReconnect(for: .terminating))
        #expect(!status.offersReconnect(for: .unavailable),
                "An unknown process is not ended, but is not eligible to reconnect")
        #expect(!status.offersReconnect(for: .interrupted))
        #expect(!status.offersReconnect(for: .failedToStart(reason: "missing")))
        #expect(!status.offersReconnect(for: .exited(code: 0)))
    }

    @Test func diagnosticsContainOnlyOpaqueIdentityAndStructuralCounts() {
        let line = TerminalAttachmentDiagnostics.line(
            event: .firstBytes, terminalID: terminalID, attempt: attempt,
            process: .running, byteCount: 4_096
        )
        #expect(line.contains("event=presentation.firstBytes"))
        #expect(line.contains("terminal=\(terminalID.rawValue.uuidString)"))
        #expect(line.contains("attempt=\(attempt.uuidString)"))
        #expect(line.contains("state=running"))
        #expect(line.contains("bytes=4096"))
        #expect(!line.contains("private-provider-command"))
        #expect(line.split(separator: " ").count == 6)

        let closed = TerminalAttachmentDiagnostics.line(
            event: .streamClosed, terminalID: terminalID, attempt: attempt, process: .running
        )
        #expect(closed.contains("event=stream.closed"))
        #expect(closed.contains("bytes=unknown"))
    }
}
#endif
