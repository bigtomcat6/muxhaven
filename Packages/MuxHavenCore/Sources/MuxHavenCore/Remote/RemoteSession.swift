import Foundation

public struct RemoteSessionReference: Hashable, Codable, Sendable {
    public let hostID: UUID
    public let terminalID: TerminalSessionID
    public init(hostID: UUID, terminalID: TerminalSessionID) { self.hostID = hostID; self.terminalID = terminalID }
}

public struct TerminalGrid: Equatable, Codable, Sendable {
    public let columns: Int
    public let rows: Int
    public init(columns: Int, rows: Int) throws {
        try TerminalLimits.validate(columns: columns, rows: rows)
        self.columns = columns; self.rows = rows
    }
    private enum CodingKeys: String, CodingKey { case columns, rows }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(columns: values.decode(Int.self, forKey: .columns), rows: values.decode(Int.self, forKey: .rows))
    }
}

/// Excludes launch-error details that may contain executable paths or launch configuration.
public enum RemoteProcessState: String, Codable, Sendable {
    case starting, running, interrupted, terminating, exited, failedToStart, unavailable
    init(_ process: TerminalProcessState) {
        switch process {
        case .starting: self = .starting
        case .running: self = .running
        case .interrupted: self = .interrupted
        case .terminating: self = .terminating
        case .exited: self = .exited
        case .failedToStart: self = .failedToStart
        case .unavailable: self = .unavailable
        }
    }
}

/// Allowlisted display data. Paths are opaque display strings, never local filesystem inputs.
/// Existing activity/evidence is copied verbatim; viewing creates no new status evidence.
public struct RemoteSessionDescriptor: Equatable, Codable, Sendable {
    public let reference: RemoteSessionReference
    public let title: String
    public let groupDisplay: String?
    public let workingDirectoryDisplay: String
    public let activity: HarnessActivity?
    public let process: RemoteProcessState
    public let exitCode: Int32?
    public let createdAt: Date
    public let lastActivityAt: Date

    public init(reference: RemoteSessionReference, title: String, groupDisplay: String?, workingDirectoryDisplay: String,
                activity: HarnessActivity?, process: RemoteProcessState, exitCode: Int32?, createdAt: Date, lastActivityAt: Date) throws {
        try validateRemoteLabel(title)
        if let groupDisplay { try validateRemoteLabel(groupDisplay) }
        self.reference = reference; self.title = title; self.groupDisplay = groupDisplay
        self.workingDirectoryDisplay = workingDirectoryDisplay; self.activity = activity
        self.process = process; self.exitCode = exitCode; self.createdAt = createdAt; self.lastActivityAt = lastActivityAt
    }

    public init(hostID: UUID, session: TerminalSession, groupDisplay: String? = nil) throws {
        let exitCode: Int32?
        if case .exited(let code) = session.process { exitCode = code } else { exitCode = nil }
        try self.init(reference: RemoteSessionReference(hostID: hostID, terminalID: session.id),
                      title: session.metadata?.customName ?? session.title, groupDisplay: groupDisplay,
                      workingDirectoryDisplay: session.workingDirectory, activity: session.activity,
                      process: RemoteProcessState(session.process), exitCode: exitCode,
                      createdAt: session.createdAt, lastActivityAt: session.lastActivityAt)
    }

    private enum CodingKeys: String, CodingKey {
        case reference, title, groupDisplay, workingDirectoryDisplay, activity, process, exitCode, createdAt, lastActivityAt
    }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(reference: values.decode(RemoteSessionReference.self, forKey: .reference),
                      title: values.decode(String.self, forKey: .title), groupDisplay: values.decodeIfPresent(String.self, forKey: .groupDisplay),
                      workingDirectoryDisplay: values.decode(String.self, forKey: .workingDirectoryDisplay),
                      activity: values.decodeIfPresent(HarnessActivity.self, forKey: .activity),
                      process: values.decode(RemoteProcessState.self, forKey: .process), exitCode: values.decodeIfPresent(Int32.self, forKey: .exitCode),
                      createdAt: values.decode(Date.self, forKey: .createdAt), lastActivityAt: values.decode(Date.self, forKey: .lastActivityAt))
    }
}

/// Requested identity is descriptive wire data, not authentication or approval.
/// The Host owns the 30-second monotonic deadline and one-pending-per-device/terminal rule.
public struct ControlRequest: Equatable, Codable, Sendable, Identifiable {
    public let id: UUID
    public let deviceID: DeviceID
    public let connectionID: UUID
    public let generation: UUID
    public let session: RemoteSessionReference
    public let attachmentID: UUID
    /// Optional dormant T1 binding. When present, this request is scoped to the exact applied
    /// snapshot position named here; the endpoint rejects it if the binding does not match the
    /// current negotiated continuity state. Absent means the legacy unnegotiated path. This
    /// field never grants authority by itself.
    public let appliedSnapshot: AppliedSnapshot?
    public init(id: UUID, deviceID: DeviceID, connectionID: UUID, generation: UUID,
                session: RemoteSessionReference, attachmentID: UUID,
                appliedSnapshot: AppliedSnapshot? = nil) {
        self.id = id; self.deviceID = deviceID; self.connectionID = connectionID; self.generation = generation
        self.session = session; self.attachmentID = attachmentID; self.appliedSnapshot = appliedSnapshot
    }
}

public struct RemoteControlPermissions: OptionSet, Hashable, Codable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let input = Self(rawValue: 1 << 0)
    public static let focus = Self(rawValue: 1 << 1)
    public static let resize = Self(rawValue: 1 << 2)
    public static let all: Self = [.input, .focus, .resize]
}

/// A Host-issued assertion. The receiver must check it against authenticated connection state;
/// decoding this value never establishes an authorization context.
public struct ControlGrant: Equatable, Codable, Sendable {
    public let deviceID: DeviceID
    public let connectionID: UUID
    public let generation: UUID
    public let session: RemoteSessionReference
    public let attachmentID: UUID
    public let epoch: UUID
    public let permissions: RemoteControlPermissions
    public let nextInputSequence: UInt64
    public init(deviceID: DeviceID, connectionID: UUID, generation: UUID, session: RemoteSessionReference,
                attachmentID: UUID, epoch: UUID, permissions: RemoteControlPermissions = .all, nextInputSequence: UInt64) {
        self.deviceID = deviceID; self.connectionID = connectionID; self.generation = generation
        self.session = session; self.attachmentID = attachmentID; self.epoch = epoch
        self.permissions = permissions; self.nextInputSequence = nextInputSequence
    }
}

public enum RemoteInputEvent: Equatable, Codable, Sendable {
    case input(Data)
    case focus(Bool)
    case resize(TerminalGrid)
}

public struct RemoteInput: Equatable, Codable, Sendable {
    public let grant: ControlGrant
    public let inputSequence: UInt64
    public let event: RemoteInputEvent
    /// Optional dormant T1 binding to the exact applied snapshot position. When present, the
    /// endpoint checks it against the negotiated continuity state before admitting this input
    /// event. Absent means the legacy unnegotiated path. This field never grants authority by
    /// itself.
    public let appliedSnapshot: AppliedSnapshot?
    public init(grant: ControlGrant, inputSequence: UInt64, event: RemoteInputEvent,
                appliedSnapshot: AppliedSnapshot? = nil) {
        self.grant = grant; self.inputSequence = inputSequence; self.event = event
        self.appliedSnapshot = appliedSnapshot
    }
}

public enum RemoteConnectionFailure: String, Error, Codable, Sendable {
    case unreachable, timeout, identityChanged, accessDenied, incompatible, cancelled, localUnavailable
}
