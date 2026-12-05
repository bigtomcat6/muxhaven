import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenAgent

struct AgentWaitDriverTests: Sendable {
    private let child = SessionRecordID(
        UUID(uuidString: "22222222-2222-4222-8222-222222222222")!)
    private let eventID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
    private let claimID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!

    private func event(claim: Bool = true) -> AgentOrchestrationEvent {
        AgentOrchestrationEvent(
            id: eventID,
            claimID: claim ? claimID : nil,
            childID: child,
            kind: .completed,
            observedAt: Date(timeIntervalSince1970: 0),
            detail: "done")
    }

    @Test func printsCompleteEventBeforeAcknowledging() async throws {
        let log = Recorder()
        let driver = AgentWaitDriver(
            perform: { command, _ in
                switch command {
                case .wait:
                    log.append("wait")
                    return .event(self.event())
                case .acknowledgeEvent(let id, let claim):
                    log.append("ack \(id.uuidString) \(claim.uuidString)")
                    return .accepted
                default:
                    return .timedOut
                }
            },
            emit: { event in log.append("emit \(event.id.uuidString)") })
        try await driver.run()
        #expect(log.values == [
            "wait",
            "emit \(eventID.uuidString)",
            "ack \(eventID.uuidString) \(claimID.uuidString)",
        ])
    }

    @Test func doesNotAcknowledgeWhenStdoutWriteFails() async {
        let log = Recorder()
        let driver = AgentWaitDriver(
            perform: { command, _ in
                switch command {
                case .wait:
                    log.append("wait")
                    return .event(self.event())
                case .acknowledgeEvent:
                    log.append("ack")
                    return .accepted
                default:
                    return .timedOut
                }
            },
            emit: { _ in throw NSError(domain: "test", code: 1) })
        await #expect(throws: (any Error).self) { try await driver.run() }
        #expect(log.values == ["wait"])
    }

    @Test func keepsOneWaitOperationAcrossSubdeadlines() async throws {
        let recorder = OperationRecorder()
        let driver = AgentWaitDriver(
            perform: { command, operationID in
                switch command {
                case .wait:
                    recorder.appendWait(operationID)
                    return recorder.waits.count == 1 ? .timedOut : .event(self.event())
                case .acknowledgeEvent:
                    recorder.appendAcknowledge(operationID)
                    return .accepted
                default:
                    return .timedOut
                }
            },
            emit: { _ in })
        try await driver.run()
        let waits = recorder.waits
        #expect(waits.count == 2)
        #expect(waits[0] == waits[1])
    }

    @Test func retriesAcknowledgementWithOneOperationID() async throws {
        let recorder = OperationRecorder()
        let driver = AgentWaitDriver(
            perform: { command, operationID in
                switch command {
                case .wait:
                    return .event(self.event())
                case .acknowledgeEvent:
                    if recorder.appendAcknowledge(operationID) == 1 {
                        throw AgentOrchestrationError.unavailable
                    }
                    return .accepted
                default:
                    return .timedOut
                }
            },
            emit: { _ in })
        try await driver.run()
        let acknowledgements = recorder.acknowledgements
        #expect(acknowledgements.count == 2)
        #expect(acknowledgements[0] == acknowledgements[1])
    }

    @Test func missingClaimFailsBeforeEmitOrAcknowledgement() async {
        let log = Recorder()
        let driver = AgentWaitDriver(
            perform: { command, _ in
                if case .wait = command { log.append("wait") }
                if case .acknowledgeEvent = command { log.append("ack") }
                return .event(self.event(claim: false))
            },
            emit: { _ in log.append("emit") })
        await #expect(throws: AgentCLIError.eventMissingClaim) { try await driver.run() }
        #expect(log.values == ["wait"])
    }
}

/// Test-only shared recorder. The lock protects the array; `@unchecked
/// Sendable` is limited to this test fixture.
private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ value: String) {
        lock.lock(); defer { lock.unlock() }
        storage.append(value)
    }

    var values: [String] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
}

/// Test-only operation recorder with the same narrow lock invariant.
private final class OperationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var waitIDs: [UUID] = []
    private var acknowledgeIDs: [UUID] = []

    func appendWait(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        waitIDs.append(id)
    }

    @discardableResult
    func appendAcknowledge(_ id: UUID) -> Int {
        lock.lock(); defer { lock.unlock() }
        acknowledgeIDs.append(id)
        return acknowledgeIDs.count
    }

    var waits: [UUID] {
        lock.lock(); defer { lock.unlock() }
        return waitIDs
    }

    var acknowledgements: [UUID] {
        lock.lock(); defer { lock.unlock() }
        return acknowledgeIDs
    }
}
