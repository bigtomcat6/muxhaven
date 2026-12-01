import Foundation

/// Portable equality evidence for the exact immutable Host publication that a
/// reviewed update was prepared against. It contains no filesystem handle or
/// machine path; the controller's authenticated deployment boundary supplies it.
public struct HostMaintenancePublicationIdentity: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public let path: String
        public let device: UInt64
        public let inode: UInt64
        public let linkCount: UInt64
        public let mode: UInt32
        public let size: Int64
        public let modifiedSeconds: Int64
        public let modifiedNanoseconds: Int64

        public init(path: String, device: UInt64, inode: UInt64, linkCount: UInt64,
                    mode: UInt32, size: Int64, modifiedSeconds: Int64,
                    modifiedNanoseconds: Int64) throws {
            guard Self.isSafeRelativePath(path),
                  mode & 0o170000 == 0o040000 || mode & 0o170000 == 0o100000,
                  size >= 0,
                  modifiedNanoseconds >= 0,
                  modifiedNanoseconds < 1_000_000_000 else {
                throw HostLifecycleIssue.invalidRuntime
            }
            self.path = path
            self.device = device
            self.inode = inode
            self.linkCount = linkCount
            self.mode = mode
            self.size = size
            self.modifiedSeconds = modifiedSeconds
            self.modifiedNanoseconds = modifiedNanoseconds
        }

        private static func isSafeRelativePath(_ path: String) -> Bool {
            guard !path.utf8.contains(0), !path.contains("\\"), !path.hasPrefix("/"),
                  path.utf8.count <= 4_096 else {
                return false
            }
            if path.isEmpty { return true }
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            return !components.isEmpty && components.allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".."
            }
        }
    }

    public let build: HostBuildKey
    public let namespace: String
    public let bundleRelativePath: String
    /// Sorted by relative path. Duplicate paths are rejected so equality cannot
    /// hide two different filesystem entries behind one projection.
    public let entries: [Entry]

    public init(build: HostBuildKey, namespace: String,
                bundleRelativePath: String, entries: [Entry]) throws {
        guard HostDeploymentNamespace.isSupported(namespace),
              Self.isSafeRelativeBundlePath(bundleRelativePath),
              !entries.isEmpty else {
            throw HostLifecycleIssue.invalidRuntime
        }
        let sorted = entries.sorted { $0.path < $1.path }
        guard Set(sorted.map(\.path)).count == sorted.count else {
            throw HostLifecycleIssue.invalidRuntime
        }
        self.build = build
        self.namespace = namespace
        self.bundleRelativePath = bundleRelativePath
        self.entries = sorted
    }

    private static func isSafeRelativeBundlePath(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 4_096, !value.hasPrefix("/"),
              !value.contains("\\"), !value.utf8.contains(0) else {
            return false
        }
        let components = value.split(separator: "/", omittingEmptySubsequences: false)
        return !components.isEmpty && components.allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }
}

/// The directory facts a review was prepared against. Selection order is the
/// existing high-water tuple for the selected channel; it is not adoption
/// provenance and is nil when no channel authorizes selection.
public struct HostMaintenanceAuthority: Codable, Equatable, Sendable {
    public let active: HostBuildKey
    public let selectionChannel: String?
    public let selectionOrder: HostDistributionOrder?
    public let targetHost: HostReference
    public let publication: HostMaintenancePublicationIdentity

    public init(active: HostBuildKey, selectionChannel: String?,
                selectionOrder: HostDistributionOrder?, targetHost: HostReference,
                publication: HostMaintenancePublicationIdentity) {
        self.active = active
        self.selectionChannel = selectionChannel
        self.selectionOrder = selectionOrder
        self.targetHost = targetHost
        self.publication = publication
    }
}

/// One immutable record/route binding in a review. A nil effect ID is an
/// authenticated already-ended historical binding, not a guessed missing
/// operation.
public struct HostMaintenanceReviewedAttempt: Codable, Equatable, Sendable {
    public let route: HostRecordRoute
    public let effectID: UUID?

    public init(route: HostRecordRoute, effectID: UUID?) {
        self.route = route
        self.effectID = effectID
    }
}

/// Full identity of one reviewed destructive effect. The terminal is the exact
/// Host ID, generation and terminal ID that the owner must still match.
public struct HostMaintenanceEffectIdentity: Codable, Equatable, Sendable {
    public let reviewID: UUID
    public let effectID: UUID
    public let recordID: SessionRecordID
    public let terminal: HostedTerminalReference

    public init(reviewID: UUID, effectID: UUID, recordID: SessionRecordID,
                terminal: HostedTerminalReference) {
        self.reviewID = reviewID
        self.effectID = effectID
        self.recordID = recordID
        self.terminal = terminal
    }
}

public struct HostMaintenanceEndRequest: Codable, Equatable, Sendable {
    public let identity: HostMaintenanceEffectIdentity
    public let driverID: UUID

    public init(identity: HostMaintenanceEffectIdentity, driverID: UUID) {
        self.identity = identity
        self.driverID = driverID
    }
}

/// Positive, owner-published proof that one ordinary End produced both a real
/// PTY end and canonical confirmed attempt cleanup. It binds the exact record,
/// operation and original attempt generation; it never grants maintenance
/// authority or permission to repeat an end.
public struct HostOrdinaryEndFact: Codable, Equatable, Sendable {
    public let recordID: SessionRecordID
    public let operationID: UUID
    public let terminal: HostedTerminalReference

    public init(recordID: SessionRecordID, operationID: UUID,
                terminal: HostedTerminalReference) {
        self.recordID = recordID
        self.operationID = operationID
        self.terminal = terminal
    }
}

public enum HostMaintenanceAdmissionState: String, Codable, Equatable, Sendable {
    case notAdmitted, admitted, revokedBeforeAdmission
}

public enum HostMaintenancePTYState: String, Codable, Equatable, Sendable {
    case unconfirmed, ended
}

public enum HostMaintenanceCleanupState: Codable, Equatable, Sendable {
    case unconfirmed
    case confirmed
    case failed(HostLifecycleIssue)
}

/// Durable facts for one reviewed effect. It carries no destructive permission.
public struct HostMaintenanceEffectStatus: Codable, Equatable, Sendable {
    public let identity: HostMaintenanceEffectIdentity
    public let admission: HostMaintenanceAdmissionState
    public let pty: HostMaintenancePTYState
    public let cleanup: HostMaintenanceCleanupState
    public let issues: [HostLifecycleIssue]
    public let evidenceRevision: UInt64
    public let conversation: HostMaintenanceConversationEvidence?

    public init(identity: HostMaintenanceEffectIdentity,
                admission: HostMaintenanceAdmissionState,
                pty: HostMaintenancePTYState,
                cleanup: HostMaintenanceCleanupState,
                issues: [HostLifecycleIssue], evidenceRevision: UInt64,
                conversation: HostMaintenanceConversationEvidence? = nil) {
        self.identity = identity
        self.admission = admission
        self.pty = pty
        self.cleanup = cleanup
        self.issues = issues
        self.evidenceRevision = evidenceRevision
        self.conversation = conversation
    }

    public var hasConfirmedOwnedExecution: Bool {
        if let conversation {
            let stop = conversation.stop.identity
            return stop.operationID == identity.effectID && stop.recordID == identity.recordID
                && stop.terminal == identity.terminal && stop.purpose == .maintenance
                && pty == .unconfirmed && cleanup == .confirmed && conversation.cleanup == .confirmed
        }
        return pty == .ended && cleanup == .confirmed
    }

    private enum CodingKeys: String, CodingKey {
        case identity, admission, pty, cleanup, issues, evidenceRevision, conversation
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(identity: try c.decode(HostMaintenanceEffectIdentity.self, forKey: .identity),
                  admission: try c.decode(HostMaintenanceAdmissionState.self, forKey: .admission),
                  pty: try c.decode(HostMaintenancePTYState.self, forKey: .pty),
                  cleanup: try c.decode(HostMaintenanceCleanupState.self, forKey: .cleanup),
                  issues: try c.decode([HostLifecycleIssue].self, forKey: .issues),
                  evidenceRevision: try c.decode(UInt64.self, forKey: .evidenceRevision),
                  conversation: try c.decodeIfPresent(HostMaintenanceConversationEvidence.self, forKey: .conversation))
        if let conversation {
            let stop = conversation.stop.identity
            guard stop.operationID == identity.effectID, stop.recordID == identity.recordID,
                  stop.terminal == identity.terminal, pty == .unconfirmed,
                  cleanup == conversation.cleanup else { throw HostLifecycleIssue.wrongOwner }
        }
    }
}

/// The owner-published portion of an effect status. Permission is never part of
/// evidence; admitted authority remains in the durable admission row.
public struct HostMaintenanceEvidence: Codable, Equatable, Sendable {
    public let pty: HostMaintenancePTYState
    public let cleanup: HostMaintenanceCleanupState
    public let issues: [HostLifecycleIssue]

    public init(pty: HostMaintenancePTYState, cleanup: HostMaintenanceCleanupState,
                issues: [HostLifecycleIssue]) {
        self.pty = pty
        self.cleanup = cleanup
        self.issues = issues
    }
}

public enum HostMaintenanceClaim: Codable, Equatable, Sendable {
    case driver(UUID)
    case observer(HostUpdateMaintenance)
}

/// Processless maintenance has its own proof branch, never `pty = ended`.
public struct HostMaintenanceConversationEvidence: Codable, Equatable, Sendable {
    public let stop: HostConversationStopReceipt
    public let cleanup: HostMaintenanceCleanupState
    public let issues: [HostLifecycleIssue]

    public init(stop: HostConversationStopReceipt, cleanup: HostMaintenanceCleanupState,
                issues: [HostLifecycleIssue]) throws {
        guard stop.identity.purpose == .maintenance else { throw HostLifecycleIssue.wrongOwner }
        self.stop = stop; self.cleanup = cleanup; self.issues = issues
    }

    private enum CodingKeys: String, CodingKey { case stop, cleanup, issues }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(stop: c.decode(HostConversationStopReceipt.self, forKey: .stop),
                      cleanup: c.decode(HostMaintenanceCleanupState.self, forKey: .cleanup),
                      issues: c.decode([HostLifecycleIssue].self, forKey: .issues))
    }
}

public enum HostMaintenanceOwnedEvidence: Codable, Equatable, Sendable {
    case pty(HostMaintenanceEvidence)
    case conversation(HostMaintenanceConversationEvidence)
}

public enum HostMaintenanceAdmissionDecision: Codable, Equatable, Sendable {
    /// The UUID is the owning invocation that received the new durable insert.
    /// It is never a reusable driver grant.
    case execute(UUID)
    case observe(HostMaintenanceEffectStatus)
}
