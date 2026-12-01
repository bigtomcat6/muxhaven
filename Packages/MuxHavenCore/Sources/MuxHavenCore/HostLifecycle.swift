import Foundation

/// Durable identity of one Host process generation.
public struct HostReference: Hashable, Codable, Sendable {
    public let hostID: UUID
    public let generation: UUID

    public init(hostID: UUID, generation: UUID) {
        self.hostID = hostID
        self.generation = generation
    }
}

/// The current Host attempt for one logical workbench record.
public struct HostedTerminalReference: Hashable, Codable, Sendable {
    public let host: HostReference
    public let terminalID: TerminalSessionID

    public init(host: HostReference, terminalID: TerminalSessionID) {
        self.host = host
        self.terminalID = terminalID
    }
}

public enum HostRuntimePhase: String, Codable, CaseIterable, Sendable {
    case ready, active, draining, retiring, retired
}

/// One immutable runtime registered in the private Host directory.
public struct HostRuntimeRecord: Codable, Equatable, Sendable {
    public let key: HostBuildKey
    public let hostID: UUID
    public let namespace: String
    public let bundleRelativePath: String
    public let phase: HostRuntimePhase

    public init(key: HostBuildKey, hostID: UUID, namespace: String,
                bundleRelativePath: String, phase: HostRuntimePhase) {
        self.key = key
        self.hostID = hostID
        self.namespace = namespace
        self.bundleRelativePath = bundleRelativePath
        self.phase = phase
    }
}

/// The directory's current routing answer for one logical record.
public struct HostRecordRoute: Codable, Equatable, Sendable {
    public let recordID: SessionRecordID
    public let current: HostedTerminalReference
    /// Per-record attempt revision; each committed route increments it by one.
    public let revision: UInt64

    public init(recordID: SessionRecordID, current: HostedTerminalReference, revision: UInt64) {
        self.recordID = recordID
        self.current = current
        self.revision = revision
    }
}

/// Exact reviewed attempt for the owner-bound End and Forget action. It is
/// captured while the original managed PTY is live and must still be the
/// directory's current route when the owner executes the destructive call.
public struct HostEndAndForgetReview: Codable, Equatable, Sendable {
    public let route: HostRecordRoute

    public init(route: HostRecordRoute) {
        self.route = route
    }
}

public struct HostDirectorySnapshot: Codable, Equatable, Sendable {
    public let revision: UInt64
    public let active: HostBuildKey?
    public let runtimes: [HostRuntimeRecord]
    public let maintenanceID: UUID?

    public init(revision: UInt64, active: HostBuildKey?, runtimes: [HostRuntimeRecord],
                maintenanceID: UUID?) {
        self.revision = revision
        self.active = active
        self.runtimes = runtimes
        self.maintenanceID = maintenanceID
    }
}

/// Desktop distribution provenance. Values are compared numerically and only
/// within an equal channel; a channel has no ordering relationship to another.
public struct HostDistributionOrder: Codable, Equatable, Sendable {
    public let channel: String
    public let major: UInt
    public let minor: UInt
    public let patch: UInt
    public let build: UInt

    public init(channel: String, major: UInt, minor: UInt, patch: UInt, build: UInt) {
        self.channel = channel
        self.major = major
        self.minor = minor
        self.patch = patch
        self.build = build
    }

    /// False for equal values and for every different channel.
    public func isNewer(than other: HostDistributionOrder) -> Bool {
        guard channel == other.channel else { return false }
        if major != other.major { return major > other.major }
        if minor != other.minor { return minor > other.minor }
        if patch != other.patch { return patch > other.patch }
        return build > other.build
    }
}

/// Stable lifecycle failures, including those carried through legacy launchFailed.
public enum HostLifecycleIssue: String, Error, Codable, Sendable {
    case unsupported
    case unavailable
    case approvalRequired
    case staleReview
    case wrongOwner
    case incompatibleSchema
    case capacityExceeded
    case sourceEndUnconfirmed
    case targetOutcomeUnknown
    case recoveryUnavailable
    case invalidRuntime
    case storageUnavailable
    case cleanupIncomplete
}

/// A capacity reservation persisted before an external launch begins.
public struct HostAllocation: Codable, Equatable, Sendable {
    public let id: UUID
    public let recordID: SessionRecordID
    public let terminalID: TerminalSessionID
    public let build: HostBuildKey
    public let activationRevision: UInt64

    public init(id: UUID, recordID: SessionRecordID, terminalID: TerminalSessionID,
                build: HostBuildKey, activationRevision: UInt64) {
        self.id = id
        self.recordID = recordID
        self.terminalID = terminalID
        self.build = build
        self.activationRevision = activationRevision
    }
}

/// Only an acknowledged end releases or transfers a capacity reservation.
public enum HostAllocationOutcome: Codable, Equatable, Sendable {
    case started(HostedTerminalReference)
    case ended
    case unknown
}

public struct HostSourceEndReceipt: Codable, Equatable, Sendable {
    public let operationID: UUID
    public let source: HostedTerminalReference
    public let context: HostRecreateContext
    public let conversationStop: HostConversationStopReceipt?
    /// The execution surface of the original routed allocation this receipt
    /// ends. It is not the destination restoration selected for the transfer.
    /// Receipts written before this field decode as nil and infer the legacy
    /// execution kind from their stop evidence and destination shape.
    public let sourceSurface: OpenCodeSurface?

    public init(operationID: UUID, source: HostedTerminalReference, context: HostRecreateContext,
                conversationStop: HostConversationStopReceipt? = nil,
                sourceSurface: OpenCodeSurface? = nil) {
        self.operationID = operationID
        self.source = source
        self.context = context
        self.conversationStop = conversationStop
        self.sourceSurface = sourceSurface
    }

    /// The execution kind this receipt proves. A processless conversation ends
    /// with its exact conversation stop; an ordinary PTY attempt carries no
    /// conversation stop. Legacy receipts had no explicit surface and are
    /// inferred from the evidence they could have contained.
    public var executionSurface: OpenCodeSurface {
        if let sourceSurface { return sourceSurface }
        if conversationStop != nil { return .conversation }
        if case .openCodeConversation = context.restoration { return .conversation }
        return .tui
    }

    public func validateExecutionKind() throws {
        switch executionSurface {
        case .conversation:
            guard let stop = conversationStop,
                  stop.identity.recordID == context.recordID,
                  stop.identity.terminal == source else {
                throw HostLifecycleIssue.sourceEndUnconfirmed
            }
            // A live upgrade ends with the exact new effect. An already-ended
            // attempt reuses the durable ordinary/maintenance stop that actually
            // ended it; the directory separately proves that exact stop row and
            // its confirmed cleanup. A surface replacement's provisional release
            // never authorizes transferring the record.
            switch stop.identity.purpose {
            case .upgrade:
                guard stop.identity.operationID == operationID else {
                    throw HostLifecycleIssue.wrongOwner
                }
            case .userEnd:
                guard stop.identity.operationID == stop.identity.allocationID else {
                    throw HostLifecycleIssue.wrongOwner
                }
            case .maintenance:
                break
            case .replacementRelease, .provisionalDiscard:
                throw HostLifecycleIssue.wrongOwner
            }
        case .tui:
            guard conversationStop == nil else { throw HostLifecycleIssue.wrongOwner }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case operationID, source, context, conversationStop, sourceSurface
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(operationID: try c.decode(UUID.self, forKey: .operationID),
                  source: try c.decode(HostedTerminalReference.self, forKey: .source),
                  context: try c.decode(HostRecreateContext.self, forKey: .context),
                  conversationStop: try c.decodeIfPresent(HostConversationStopReceipt.self, forKey: .conversationStop),
                  sourceSurface: try c.decodeIfPresent(OpenCodeSurface.self, forKey: .sourceSurface))
        try validateExecutionKind()
    }
}

public enum HostConversationStopPurpose: String, Codable, CaseIterable, Sendable {
    case replacementRelease, provisionalDiscard, userEnd, upgrade, maintenance
}

/// Exact service commitment and authority being stopped. Allocation identifies
/// the owned lifetime; operation identifies the effect requesting its release.
public struct HostConversationStopIdentity: Codable, Equatable, Sendable {
    public let recordID: SessionRecordID
    public let allocationID: UUID
    public let operationID: UUID
    public let terminal: HostedTerminalReference
    public let ticket: OpenCodeServiceTicket
    public let purpose: HostConversationStopPurpose
    public let surface: OpenCodeSurface

    public init(recordID: SessionRecordID, allocationID: UUID, operationID: UUID,
                terminal: HostedTerminalReference, ticket: OpenCodeServiceTicket,
                purpose: HostConversationStopPurpose) {
        self.recordID = recordID; self.allocationID = allocationID; self.operationID = operationID
        self.terminal = terminal; self.ticket = ticket; self.purpose = purpose; surface = .conversation
    }
}

/// Only the owning client may publish this after joining its work and closing
/// admission/callback publication. A projection, EOF, cancellation or absent
/// lease cannot construct a weaker positive receipt. Canonical execution cleanup
/// remains a separate required fact at End/upgrade/maintenance boundaries.
public struct HostConversationStopReceipt: Codable, Equatable, Sendable {
    public let identity: HostConversationStopIdentity
    public let actionAdmissionClosed: Bool
    public let ownedWorkQuiesced: Bool
    public let callbacksFenced: Bool

    public init(identity: HostConversationStopIdentity, actionAdmissionClosed: Bool,
                ownedWorkQuiesced: Bool, callbacksFenced: Bool) throws {
        guard identity.surface == .conversation,
              identity.ticket.hostGeneration == identity.terminal.host.generation,
              identity.ticket.launch.terminalID == identity.terminal.terminalID else {
            throw HostLifecycleIssue.wrongOwner
        }
        guard actionAdmissionClosed, ownedWorkQuiesced, callbacksFenced else {
            throw HostLifecycleIssue.sourceEndUnconfirmed
        }
        self.identity = identity; self.actionAdmissionClosed = actionAdmissionClosed
        self.ownedWorkQuiesced = ownedWorkQuiesced; self.callbacksFenced = callbacksFenced
    }

    public func validate(expected: HostConversationStopIdentity) throws {
        guard identity == expected else { throw HostLifecycleIssue.wrongOwner }
    }

    private enum CodingKeys: String, CodingKey {
        case identity, actionAdmissionClosed, ownedWorkQuiesced, callbacksFenced
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(identity: c.decode(HostConversationStopIdentity.self, forKey: .identity),
                      actionAdmissionClosed: c.decode(Bool.self, forKey: .actionAdmissionClosed),
                      ownedWorkQuiesced: c.decode(Bool.self, forKey: .ownedWorkQuiesced),
                      callbacksFenced: c.decode(Bool.self, forKey: .callbacksFenced))
    }
}

/// Wire/storage discrimination is deliberate: no conversation receipt is PTY
/// observation, and unknown cases fail decoding rather than downgrade.
public enum HostOwnedExecutionStopEvidence: Codable, Equatable, Sendable {
    case pty(HostOrdinaryEndFact)
    case conversation(HostConversationStopReceipt)
}

/// Immutable same-Host request. The fingerprint is a digest of execution inputs
/// (including draft identity/content), never the draft itself. Context revision
/// is independent of the directory route revision.
public struct HostSurfaceReplacementRequest: Codable, Equatable, Sendable {
    public let id: UUID
    public let build: HostBuildKey
    public let source: HostRecordRoute
    public let sourceContext: HostRecreateContext
    public let sourceSurface: OpenCodeSurface
    public let destination: OpenCodeSurface
    public let replacementID: TerminalSessionID
    public let requestFingerprint: String

    public init(id: UUID, build: HostBuildKey, source: HostRecordRoute,
                sourceContext: HostRecreateContext, sourceSurface: OpenCodeSurface,
                destination: OpenCodeSurface, replacementID: TerminalSessionID,
                requestFingerprint: String) throws {
        guard source.recordID == sourceContext.recordID,
              source.current.terminalID != replacementID, source.revision < UInt64(Int64.max),
              sourceContext.sourceRevision <= UInt64(Int64.max), sourceSurface != destination,
              requestFingerprint.utf8.count == 64,
              requestFingerprint.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw HostLifecycleIssue.staleReview
        }
        self.id = id; self.build = build; self.source = source; self.sourceContext = sourceContext
        self.sourceSurface = sourceSurface; self.destination = destination
        self.replacementID = replacementID; self.requestFingerprint = requestFingerprint
    }

    public var replacementRoute: HostRecordRoute {
        HostRecordRoute(recordID: source.recordID,
                        current: HostedTerminalReference(host: source.current.host, terminalID: replacementID),
                        revision: source.revision + 1)
    }

    private enum CodingKeys: String, CodingKey {
        case id, build, source, sourceContext, sourceSurface, destination, replacementID, requestFingerprint
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: c.decode(UUID.self, forKey: .id), build: c.decode(HostBuildKey.self, forKey: .build),
                      source: c.decode(HostRecordRoute.self, forKey: .source),
                      sourceContext: c.decode(HostRecreateContext.self, forKey: .sourceContext),
                      sourceSurface: c.decode(OpenCodeSurface.self, forKey: .sourceSurface),
                      destination: c.decode(OpenCodeSurface.self, forKey: .destination),
                      replacementID: c.decode(TerminalSessionID.self, forKey: .replacementID),
                      requestFingerprint: c.decode(String.self, forKey: .requestFingerprint))
    }
}

/// Recorded only after acknowledged creation of the replacement lifetime.
public struct HostSurfaceReplacementPrepared: Codable, Equatable, Sendable {
    public let replacement: HostedTerminalReference
    public let context: HostRecreateContext
    public init(replacement: HostedTerminalReference, context: HostRecreateContext) {
        self.replacement = replacement; self.context = context
    }
}

public enum HostSurfaceReplacementPhase: String, Codable, Sendable {
    case reserved, prepared, committed, completed, aborted
}

/// Positive PTY observation retains its existing proof contract. Conversation
/// release additionally binds purpose/ticket and canonical cleanup. `notStarted`
/// is allowed only before the durable start-intent fence, never after uncertainty.
public enum HostSurfaceReplacementCleanup: Codable, Equatable, Sendable {
    case notStarted
    case pty(HostOrdinaryEndFact)
    case conversation(HostConversationStopReceipt, cleanup: HostMaintenanceCleanupState)
}

public struct HostSurfaceReplacementState: Codable, Equatable, Sendable {
    public let request: HostSurfaceReplacementRequest
    public let prepared: HostSurfaceReplacementPrepared?
    public let phase: HostSurfaceReplacementPhase
    public let cleanup: HostSurfaceReplacementCleanup?
    public init(request: HostSurfaceReplacementRequest, prepared: HostSurfaceReplacementPrepared?,
                phase: HostSurfaceReplacementPhase, cleanup: HostSurfaceReplacementCleanup?) {
        self.request = request; self.prepared = prepared; self.phase = phase; self.cleanup = cleanup
    }
}

public struct HostRetirementReceipt: Codable, Equatable, Sendable {
    public let host: HostReference
    public let directoryRevision: UInt64

    public init(host: HostReference, directoryRevision: UInt64) {
        self.host = host
        self.directoryRevision = directoryRevision
    }
}

/// One registered Host build as seen by the workbench facade: the discovery
/// record, the executing Host's negotiated info when reachable, its live
/// terminal count and a local problem description when it is not.
public struct HostRuntimeSummary: Codable, Equatable, Sendable {
    public let runtime: HostRuntimeRecord
    public let info: HostRuntimeInfo?
    public let liveCount: Int
    public let problem: String?

    public init(runtime: HostRuntimeRecord, info: HostRuntimeInfo?,
                liveCount: Int, problem: String?) {
        self.runtime = runtime
        self.info = info
        self.liveCount = liveCount
        self.problem = problem
    }
}
