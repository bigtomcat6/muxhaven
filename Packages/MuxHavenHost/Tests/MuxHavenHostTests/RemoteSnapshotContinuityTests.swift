#if os(macOS)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite struct RemoteSnapshotContinuityFenceTests {
    private func fixture() -> (session: RemoteSessionReference, attachmentID: UUID) {
        (RemoteSessionReference(hostID: UUID(), terminalID: TerminalSessionID()), UUID())
    }

    @Test func firstLifetimeIsProvenAndCutNamesExactLifetimeEnds() throws {
        let (session, attachmentID) = fixture()
        let first = UUID(), second = UUID()
        var fence = RemoteSnapshotContinuityFence(session: session, attachmentID: attachmentID,
                                                  snapshotID: first)
        #expect(fence.phase == .proven(position: 1))
        #expect(fence.predecessor == nil)
        #expect(fence.permitsInput)
        // Lifetime must be marked delivered (snapshot chunks drained) before deltas or a cut.
        let firstDelivered = fence.markDelivered(snapshotID: first)
        #expect(firstDelivered)
        try fence.deliver(position: 2)
        try fence.deliver(position: 3)

        let transition = try fence.cut(snapshotID: second, position: 4)
        #expect(transition.session == session)
        #expect(transition.attachmentID == attachmentID)
        #expect(transition.predecessor == PassiveStreamPosition(
            attachmentID: attachmentID, snapshotID: first, position: 3))
        #expect(transition.successor == PassiveStreamPosition(
            attachmentID: attachmentID, snapshotID: second, position: 4))
        #expect(fence.predecessor == transition.predecessor)
        #expect(fence.lifetime == .init(snapshotID: second, opening: 4, last: 4, delivered: false))
        #expect(fence.phase == .fenced)
        #expect(!fence.permitsInput)
    }

    /// The cut record the Host enqueues must satisfy the same Core contract a client decodes.
    @Test func cutRecordPassesTheWireContract() throws {
        let (session, attachmentID) = fixture()
        let first = UUID(), second = UUID()
        var fence = RemoteSnapshotContinuityFence(session: session, attachmentID: attachmentID,
                                                  snapshotID: first)
        let lifetimeDelivered = fence.markDelivered(snapshotID: first)
        #expect(lifetimeDelivered)
        let transition = try fence.cut(snapshotID: second, position: 2)
        let message = try RemoteMessage(requestID: UUID(), connectionID: UUID(),
                                        generation: UUID(), sequence: 1,
                                        payload: .continuityTransition(transition))
        let decoded = try RemoteMessage.decodeFrame(message.encodedFrame())
        #expect(decoded.payload == .continuityTransition(transition))
    }

    @Test func nonContiguousDeltaOrCutFailsClosed() throws {
        let (session, attachmentID) = fixture()
        var fence = RemoteSnapshotContinuityFence(session: session, attachmentID: attachmentID,
                                                  snapshotID: UUID())
        #expect(throws: RemoteSnapshotContinuityError.nonContiguousPosition) {
            try fence.deliver(position: 3)
        }
        #expect(throws: RemoteSnapshotContinuityError.nonContiguousPosition) {
            try fence.cut(snapshotID: UUID(), position: 0)
        }
        #expect(fence.phase == .proven(position: 1))
        #expect(fence.lifetime.last == 1)
    }

    @Test func proofMustNameTheCurrentLifetimeAndDeliveredPosition() throws {
        let (session, attachmentID) = fixture()
        let first = UUID(), second = UUID()
        var fence = RemoteSnapshotContinuityFence(session: session, attachmentID: attachmentID,
                                                  snapshotID: first)
        let firstDelivered = fence.markDelivered(snapshotID: first)
        #expect(firstDelivered)
        _ = try fence.cut(snapshotID: second, position: 2)
        let secondDelivered = fence.markDelivered(snapshotID: second)
        #expect(secondDelivered)
        try fence.deliver(position: 3)

        let foreignAttachment = UUID()
        let undelivered = PassiveStreamPosition(attachmentID: attachmentID,
                                                snapshotID: second, position: 4)
        let retired = PassiveStreamPosition(attachmentID: attachmentID,
                                            snapshotID: first, position: 1)
        for proof in [undelivered, retired,
                      PassiveStreamPosition(attachmentID: foreignAttachment,
                                            snapshotID: second, position: 2)] {
            #expect(throws: RemoteSnapshotContinuityError.staleProof) {
                try fence.prove(proof)
            }
        }
        // A failed proof never changes the fenced seat.
        #expect(fence.phase == .fenced)
        #expect(!fence.permitsInput)

        try fence.prove(PassiveStreamPosition(attachmentID: attachmentID,
                                              snapshotID: second, position: 2))
        #expect(fence.phase == .proven(position: 2))
        #expect(fence.permitsInput)
        // The client may prove a later delivered position, never an earlier one.
        try fence.prove(PassiveStreamPosition(attachmentID: attachmentID,
                                              snapshotID: second, position: 3))
        #expect(fence.phase == .proven(position: 3))
        #expect(throws: RemoteSnapshotContinuityError.staleProof) {
            try fence.prove(PassiveStreamPosition(attachmentID: attachmentID,
                                                  snapshotID: second, position: 2))
        }
    }

    /// A proof for a lifetime the Host has already retired can never unfence its successor.
    @Test func retiredLifetimeProofNeverUnfencesASuccessor() throws {
        let (session, attachmentID) = fixture()
        let first = UUID(), second = UUID(), third = UUID()
        var fence = RemoteSnapshotContinuityFence(session: session, attachmentID: attachmentID,
                                                  snapshotID: first)
        let firstDelivered = fence.markDelivered(snapshotID: first)
        #expect(firstDelivered)
        _ = try fence.cut(snapshotID: second, position: 2)
        let secondDelivered = fence.markDelivered(snapshotID: second)
        #expect(secondDelivered)
        try fence.deliver(position: 3)
        _ = try fence.cut(snapshotID: third, position: 4)
        #expect(fence.phase == .fenced)
        for stale in [first, second] {
            #expect(throws: RemoteSnapshotContinuityError.staleProof) {
                try fence.prove(PassiveStreamPosition(attachmentID: attachmentID,
                                                      snapshotID: stale, position: 2))
            }
        }
        #expect(fence.phase == .fenced)
        let thirdDelivered = fence.markDelivered(snapshotID: third)
        #expect(thirdDelivered)
        try fence.prove(PassiveStreamPosition(attachmentID: attachmentID,
                                              snapshotID: third, position: 4))
        #expect(fence.permitsInput)
    }

    /// Delivery gating: until the successor snapshot's exact bytes drain, the fence may not
    /// record a delta, cut again, or unfence on a proof. A merely declared transition or a
    /// queued frame is never delivery.
    @Test func deltaCutAndProofBeforeSnapshotDeliveryFailClosed() throws {
        let (session, attachmentID) = fixture()
        let first = UUID(), second = UUID()
        var fence = RemoteSnapshotContinuityFence(session: session, attachmentID: attachmentID,
                                                  snapshotID: first)
        // The first lifetime opens undelivered: its own chunks must drain too.
        #expect(!fence.lifetime.delivered)
        #expect(throws: RemoteSnapshotContinuityError.nonContiguousPosition) {
            try fence.deliver(position: 2)
        }
        #expect(throws: RemoteSnapshotContinuityError.nonContiguousPosition) {
            try fence.cut(snapshotID: second, position: 2)
        }
        #expect(fence.lifetime.snapshotID == first)
        #expect(fence.generation == 0)

        let firstDelivered = fence.markDelivered(snapshotID: first)
        #expect(firstDelivered)
        _ = try fence.cut(snapshotID: second, position: 2)
        // The successor is fenced and undelivered: only an actually delivered position may
        // free input, so even its exact opening position cannot prove yet.
        #expect(throws: RemoteSnapshotContinuityError.staleProof) {
            try fence.prove(PassiveStreamPosition(attachmentID: attachmentID,
                                                  snapshotID: second, position: 2))
        }
        #expect(throws: RemoteSnapshotContinuityError.nonContiguousPosition) {
            try fence.deliver(position: 3)
        }
        #expect(!fence.permitsInput)

        let successorDelivered = fence.markDelivered(snapshotID: second)
        #expect(successorDelivered)
        try fence.prove(PassiveStreamPosition(attachmentID: attachmentID,
                                              snapshotID: second, position: 2))
        #expect(fence.permitsInput)
    }

    /// A late delivery mark for a lifetime the fence already retired must never unfence its
    /// successor: the snapshot ID is the only identity it may honour.
    @Test func markDeliveredForARetiredSnapshotChangesNothing() throws {
        let (session, attachmentID) = fixture()
        let first = UUID(), second = UUID()
        var fence = RemoteSnapshotContinuityFence(session: session, attachmentID: attachmentID,
                                                  snapshotID: first)
        let firstDelivered = fence.markDelivered(snapshotID: first)
        #expect(firstDelivered)
        _ = try fence.cut(snapshotID: second, position: 2)

        let unrelatedMark = fence.markDelivered(snapshotID: UUID())
        #expect(!unrelatedMark)
        let retiredMark = fence.markDelivered(snapshotID: first)
        #expect(!retiredMark)
        #expect(fence.lifetime.snapshotID == second)
        #expect(!fence.lifetime.delivered)
        #expect(throws: RemoteSnapshotContinuityError.staleProof) {
            try fence.prove(PassiveStreamPosition(attachmentID: attachmentID,
                                                  snapshotID: second, position: 2))
        }
    }

    /// Each cut advances the attachment-local input-lane ticket exactly once, and only a cut
    /// that opened a successor advances it. A rejected cut leaves the ticket untouched.
    @Test func cutAdvancesTheLaneTicketOnlyOnSuccess() throws {
        let (session, attachmentID) = fixture()
        let first = UUID(), second = UUID()
        var fence = RemoteSnapshotContinuityFence(session: session, attachmentID: attachmentID,
                                                  snapshotID: first)
        #expect(fence.generation == 0)
        let cutDelivered = fence.markDelivered(snapshotID: first)
        #expect(cutDelivered)
        #expect(throws: RemoteSnapshotContinuityError.nonContiguousPosition) {
            try fence.cut(snapshotID: second, position: 5)
        }
        #expect(fence.generation == 0)
        _ = try fence.cut(snapshotID: second, position: 2)
        #expect(fence.generation == 1)
        // A second cut is refused while the successor is undelivered, so the ticket cannot
        // run ahead of the lifetime a client could have applied.
        let successorDelivered = fence.markDelivered(snapshotID: second)
        #expect(successorDelivered)
        _ = try fence.cut(snapshotID: UUID(), position: 3)
        #expect(fence.generation == 2)
    }
}
#endif