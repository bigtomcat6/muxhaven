import Foundation
import MuxHavenCore

/// A source-end review that changed during a destructive-admission boundary.
/// It is distinct from cleanup failure so the caller records `staleReview`
/// instead of an unconfirmed cleanup that never started.
struct SourceEndAdmissionFailure: Error, Sendable {
    let issue: HostLifecycleIssue
}

/// The recovery-target facts that a source-end review names. Ordinary status,
/// output, attachment and expected process-shutdown changes are deliberately
/// absent.
struct HostSourceEndFacts: Equatable, Sendable {
    let harness: HarnessKind
    let workingDirectory: String
    let configuration: OpenCodeConfigurationReference?
    let sessionID: HarnessSessionID?
    let resume: OpenCodeResumeContext?
    let surface: OpenCodeSurface?
    let tabs: [HarnessSessionID]?
    let selected: HarnessSessionID?
    let nativeTabs: [HarnessSessionID]?
    let nativeRoute: OpenCodeNativeRoute?

    init(_ session: TerminalSession, harness: HarnessKind? = nil) {
        self.harness = harness ?? session.recoveryHarness ?? session.harness
        workingDirectory = session.workingDirectory
        configuration = session.openCodeConfiguration
        sessionID = session.harnessSessionID
        var normalized = session.openCodeResume
        // Attribution is ephemeral and is never part of the recovery target.
        normalized?.launch.bridgeID = nil
        resume = normalized
        surface = session.surface
        tabs = session.openCodeConversationTabs
        selected = session.openCodeConversationSelected
        nativeTabs = session.surface == .conversation ? nil : session.openCodeNativeTabs?.snapshot.tabs.map(\.sessionID)
        nativeRoute = session.surface == .conversation ? nil : session.openCodeNativeTabs?.snapshot.route
    }
}

/// A snapshot read on the owning HostedTerminal queue. The stamp and `session`
/// are captured together so admission cannot qualify a fact the stamp did not
/// cover.
struct HostSourceEndLiveState: Sendable {
    let session: TerminalSession
    let stamp: UInt64
    /// The dependency delivered the owning child-reap callback for this exact
    /// terminal. A `.terminating` handoff, timeout, EOF or missing pointer is
    /// false.
    let processEndObserved: Bool
}

/// The capability handed to the effect owners. `assertAdmitted` is the async
/// precheck used after an owner await; `submit` performs the permit check and a
/// strictly local irreversible starter in one leaf-lock boundary.
final class HostSourceEndCommitment: @unchecked Sendable {
    let identity: HostSourceEndAdmission.Identity
    private let admission: HostSourceEndAdmission

    init(identity: HostSourceEndAdmission.Identity,
         admission: HostSourceEndAdmission) {
        self.identity = identity
        self.admission = admission
    }

    func assertAdmitted() throws {
        do { try admission.admits(identity) }
        catch is HostSourceEndAdmission.Rejection { throw SourceEndAdmissionFailure(issue: .staleReview) }
    }

    func assertMatches(_ stop: HostConversationStopIdentity) throws {
        guard identity.operationID == stop.operationID, identity.recordID == stop.recordID,
              identity.terminalID == stop.terminal.terminalID, identity.hostID == stop.terminal.host.hostID,
              identity.generation == stop.terminal.host.generation else { throw HostLifecycleIssue.wrongOwner }
    }

    func submit<T>(_ submission: () throws -> T) throws -> T {
        do { return try admission.submit(identity, submission) }
        catch is HostSourceEndAdmission.Rejection { throw SourceEndAdmissionFailure(issue: .staleReview) }
    }

    func disarm() { admission.disarm(identity) }
}

/// A narrow, revocable permit for one source-end attempt.
///
/// Synchronization: `lock` is a leaf. It is never held across `await`, SQLite,
/// a provider response, a process wait, an actor call or a synchronous queue
/// join. Only the strictly local `submit` starter runs under it. HostedTerminal advances the stamp
/// on its serial queue after accepting an eligible recovery-context change and
/// before publishing the changed snapshot. Effect owners read the same cell
/// immediately before submitting their irreversible work. A later attempt may
/// replace an old permit only through its own fresh review; the old closure
/// still names the old identity and therefore fails closed.
final class HostSourceEndAdmission: @unchecked Sendable {
    struct Identity: Equatable, Sendable {
        let operationID: UUID
        let recordID: SessionRecordID
        let terminalID: TerminalSessionID
        let hostID: UUID
        let generation: UUID
        let contextRevision: UInt64
    }

    struct Rejection: Error, Equatable, Sendable {}

    private struct Active {
        let identity: Identity
        let stamp: UInt64
    }

    private let lock = NSLock()
    private var stamp: UInt64 = 0
    private var active: Active?
    private var revoked = false
    // Logical admission, not a lock held by a suspended caller. Conversation
    // owners refuse new mutations while a final publication owns this fence.
    private var contextMutations: Set<UUID> = []
    private var contextPublication: Identity?

    var currentStamp: UInt64 { lock.withLock { stamp } }
    var hasContextPublication: Bool { lock.withLock { contextPublication != nil } }

    func beginContextMutation() throws -> UUID {
        try lock.withLock {
            guard contextPublication == nil else { throw SourceEndAdmissionFailure(issue: .staleReview) }
            let token = UUID()
            contextMutations.insert(token)
            return token
        }
    }

    func finishContextMutation(_ token: UUID) {
        _ = lock.withLock { contextMutations.remove(token) }
    }

    func beginContextPublication(_ identity: Identity, expectedStamp: UInt64) throws {
        try lock.withLock {
            guard contextPublication == nil, contextMutations.isEmpty,
                  active == nil || active?.identity == identity,
                  stamp == expectedStamp else { throw SourceEndAdmissionFailure(issue: .staleReview) }
            active = Active(identity: identity, stamp: expectedStamp)
            revoked = false
            contextPublication = identity
        }
    }

    @discardableResult
    func finishContextPublication(_ identity: Identity) -> Bool {
        lock.withLock {
            guard contextPublication == identity else { return false }
            contextPublication = nil
            if active?.identity == identity { active = nil; revoked = false }
            return true
        }
    }

    /// True only while an admitted source-end permit is armed. The terminal
    /// owner uses this to distinguish the admitted destructive end from an
    /// ordinary user exit: only the admitted operation preserves the prior
    /// recovery target for the reviewed upgrade context.
    var hasArmedPermit: Bool { lock.withLock { active != nil } }

    func arm(_ identity: Identity, expectedStamp: UInt64) throws {
        try lock.withLock {
            guard stamp == expectedStamp, contextPublication == nil else { throw Rejection() }
            active = Active(identity: identity, stamp: expectedStamp)
            revoked = false
        }
    }

    func disarm(_ identity: Identity) {
        lock.withLock {
            guard active?.identity == identity else { return }
            active = nil
            revoked = false
        }
    }

    /// Sticky for the current permit: returning to the old facts must never
    /// revalidate a review that observed the change.
    func contextChanged() {
        lock.withLock {
            stamp &+= 1
            if active != nil { revoked = true }
        }
    }

    func admits(_ identity: Identity) throws {
        try lock.withLock {
            guard let active, active.identity == identity, !revoked,
                  stamp == active.stamp else {
                throw Rejection()
            }
        }
    }

    /// Checks the permit and starts the already-prepared local irreversible
    /// effect under the same leaf lock. `submission` must be synchronous and
    /// strictly local: it may enqueue a PTY terminate, resume a prepared HTTP
    /// task or remove an actor-owned lease while starting its drain. It must not
    /// await, call SQLite, wait for a process or synchronously join a queue.
    func submit<T>(_ identity: Identity, _ submission: () throws -> T) throws -> T {
        try lock.withLock {
            guard let active, active.identity == identity, !revoked,
                  stamp == active.stamp else {
                throw Rejection()
            }
            return try submission()
        }
    }
}
