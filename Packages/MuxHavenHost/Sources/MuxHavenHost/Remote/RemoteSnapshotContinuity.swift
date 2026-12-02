import Foundation
import MuxHavenCore

enum RemoteSnapshotContinuityError: Error, Equatable, Sendable {
    /// A delta or a cut skipped a producer position. The producer is attachment-local and
    /// strictly contiguous, so a jump means an event was lost and no grid can be paired with
    /// the bytes that follow it.
    case nonContiguousPosition
    /// A proof named a retired lifetime, a foreign attachment, or a position this Host never
    /// delivered. A proof never unfences a successor and never stands in for input admission.
    case staleProof
}

/// The Host-side half of the approved snapshot-continuity capability: one fence per attached
/// presentation, recording the exact producer lifetime chain.
///
/// A fence deliberately mints no authority. It does not issue a control grant, an epoch or an
/// input acknowledgement. A proven fence only stops fencing this attachment's existing input
/// lane, and the control grant plus the coordinator's monotone input sequence stay exactly as
/// issued; a snapshot acknowledgement is never promoted to an input acknowledgement.
///
/// Dormancy: the gateway constructs fences only through its internal synthetic continuity
/// seam. Production never negotiates `RemoteCapabilities.snapshotContinuity`, never emits or
/// accepts a transition/proof record, and therefore never constructs this type. A served
/// connection's legacy reset behavior (established synchronization surviving a contiguous Host
/// reset) is unchanged in a shipped build.
struct RemoteSnapshotContinuityFence: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        /// A reset opened a successor lifetime and the client has not proved that it applied
        /// that successor. Input stays closed until the exact proof arrives.
        case fenced
        /// The client proved an exact applied position inside the current lifetime.
        case proven(position: UInt64)
    }

    /// One producer snapshot lifetime. `opening` is the producer position of the reset that
    /// began the lifetime; `last` is the highest producer position delivered inside it.
    struct Lifetime: Equatable, Sendable {
        let snapshotID: UUID
        let opening: UInt64
        var last: UInt64
    }

    let session: RemoteSessionReference
    let attachmentID: UUID
    private(set) var lifetime: Lifetime
    private(set) var predecessor: PassiveStreamPosition?
    private(set) var phase: Phase

    /// Opens the first lifetime of a freshly attached presentation. Producer positions are
    /// attachment-local and the first passive reset is always exactly position 1; the existing
    /// attach/synchronized handshake is that lifetime's proof, so it opens already proven.
    init(session: RemoteSessionReference, attachmentID: UUID, snapshotID: UUID) {
        self.session = session
        self.attachmentID = attachmentID
        lifetime = Lifetime(snapshotID: snapshotID, opening: 1, last: 1)
        predecessor = nil
        phase = .proven(position: 1)
    }

    var permitsInput: Bool {
        if case .proven = phase { return true }
        return false
    }

    /// Records one delivered delta in the current lifetime. The gateway already rejects a
    /// forward gap, so this repeats the exact-continuity requirement in the fence's own terms
    /// and advances the range a later proof may name.
    mutating func deliver(position: UInt64) throws {
        guard lifetime.last < .max, position == lifetime.last + 1 else {
            throw RemoteSnapshotContinuityError.nonContiguousPosition
        }
        lifetime.last = position
    }

    /// Records a reset that retires the current lifetime and opens `snapshotID` at `position`.
    /// The returned record names the exact predecessor end and successor start, so a client can
    /// never reconcile the reset against a different lifetime or an unrelated attachment.
    mutating func cut(snapshotID: UUID, position: UInt64) throws -> SnapshotLifetimeTransition {
        guard lifetime.last < .max, position == lifetime.last + 1 else {
            throw RemoteSnapshotContinuityError.nonContiguousPosition
        }
        let retired = PassiveStreamPosition(attachmentID: attachmentID,
                                            snapshotID: lifetime.snapshotID,
                                            position: lifetime.last)
        let successor = PassiveStreamPosition(attachmentID: attachmentID,
                                              snapshotID: snapshotID, position: position)
        predecessor = retired
        lifetime = Lifetime(snapshotID: snapshotID, opening: position, last: position)
        phase = .fenced
        return SnapshotLifetimeTransition(session: session, attachmentID: attachmentID,
                                          predecessor: retired, successor: successor)
    }

    /// Admits the client's proof that it applied a position of the current lifetime.
    ///
    /// A proof naming a retired lifetime, a foreign attachment, a position the Host never
    /// delivered, or a position that moves the seat backwards fails closed: the fence never
    /// unfences on stale evidence, so no old frame or queued effect can inherit a successor.
    /// An equal position is idempotent; a later position only advances the seat.
    mutating func prove(_ applied: PassiveStreamPosition) throws {
        guard applied.attachmentID == attachmentID,
              applied.snapshotID == lifetime.snapshotID,
              applied.position >= lifetime.opening,
              applied.position <= lifetime.last else {
            throw RemoteSnapshotContinuityError.staleProof
        }
        switch phase {
        case .fenced:
            phase = .proven(position: applied.position)
        case .proven(let proven):
            guard applied.position >= proven else {
                throw RemoteSnapshotContinuityError.staleProof
            }
            phase = .proven(position: applied.position)
        }
    }
}