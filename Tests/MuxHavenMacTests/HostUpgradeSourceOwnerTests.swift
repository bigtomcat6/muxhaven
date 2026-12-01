#if os(macOS)
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenMac

/// The late review/confirmation probe must accept a same-Host restart for an
/// already-ended attempt without accepting a changed route or a live generation
/// mismatch.
struct HostUpgradeSourceOwnerTests {
    private func key(_ character: Character) throws -> HostBuildKey {
        try HostBuildKey(rawValue: String(repeating: String(character), count: 64))
    }

    private func scenario() throws -> (plan: HostUpgradePlan, terminal: TerminalSession,
                                       originalOwner: HostRuntimeInfo, restartedOwner: HostRuntimeInfo) {
        let recordID = SessionRecordID()
        let terminalID = TerminalSessionID()
        let hostID = UUID()
        let originalGeneration = UUID(), restartedGeneration = UUID()
        let route = HostRecordRoute(
            recordID: recordID,
            current: HostedTerminalReference(
                host: HostReference(hostID: hostID, generation: originalGeneration),
                terminalID: terminalID),
            revision: 1)
        let context = HostRecreateContext(
            recordID: recordID, metadata: SessionMetadata(),
            restoration: .shell(directory: "/tmp"), sourceRevision: 1)
        let plan = HostUpgradePlan(id: UUID(), route: route,
                                   target: try key("a"), context: context)
        let terminal = TerminalSession(
            id: terminalID, title: "Ended", workingDirectory: "/tmp",
            harness: .shell, process: .exited(code: 0), recordID: recordID)
        let originalOwner = HostRuntimeInfo(
            buildIdentity: nil, hostID: hostID, generation: originalGeneration)
        let restartedOwner = HostRuntimeInfo(
            buildIdentity: nil, hostID: hostID, generation: restartedGeneration)
        return (plan, terminal, originalOwner, restartedOwner)
    }

    @Test func endedAttemptKeepsItsRouteThroughASameHostRestart() throws {
        let (plan, terminal, originalOwner, restartedOwner) = try scenario()
        #expect(plan.matchesCurrentSource(terminal, owner: originalOwner))
        #expect(plan.matchesCurrentSource(terminal, owner: restartedOwner))

        // A different logical Host is never a restart of the reviewed owner.
        let otherHost = HostRuntimeInfo(
            buildIdentity: nil, hostID: UUID(), generation: restartedOwner.generation)
        #expect(!plan.matchesCurrentSource(terminal, owner: otherHost))

        // A changed route terminal or record is a different source attempt.
        let changedTerminal = TerminalSession(
            id: TerminalSessionID(), title: terminal.title,
            workingDirectory: terminal.workingDirectory, harness: terminal.harness,
            process: terminal.process, createdAt: terminal.createdAt,
            lastActivityAt: terminal.lastActivityAt, recordID: terminal.recordID,
            metadata: terminal.metadata, surface: terminal.surface)
        #expect(!plan.matchesCurrentSource(changedTerminal, owner: restartedOwner))
        var changedRecord = terminal
        changedRecord.recordID = SessionRecordID()
        #expect(!plan.matchesCurrentSource(changedRecord, owner: restartedOwner))

        // Changing liveness in place is not the reviewed attempt either.
        var live = terminal
        live.process = .running
        #expect(!plan.matchesCurrentSource(live, owner: restartedOwner))
    }

    @Test func liveAttemptStillRequiresTheReviewedExecutingGeneration() throws {
        let (plan, ended, originalOwner, restartedOwner) = try scenario()
        var live = ended
        live.process = .running
        #expect(plan.matchesCurrentSource(live, owner: originalOwner))
        #expect(!plan.matchesCurrentSource(live, owner: restartedOwner))
    }
}
#endif
