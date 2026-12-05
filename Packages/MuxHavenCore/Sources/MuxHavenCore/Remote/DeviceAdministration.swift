import Foundation

/// Local Unix administration only. These values are never remote protocol operations.
public enum DeviceAccessAvailability: String, Codable, Sendable { case unsupported, disabled, available, unavailable }
public struct LANSharingStatus: Equatable, Codable, Sendable {
    public var enabled: Bool
    public var interface: String?
    public var address: String?
    public var port: UInt16?
    public var boundEndpoint: LANEndpoint?
    public var deviceID: DeviceID?
    public var availability: DeviceAccessAvailability
    public var problem: String?
    public init(enabled: Bool = false, interface: String? = nil, address: String? = nil, port: UInt16? = nil,
                boundEndpoint: LANEndpoint? = nil, deviceID: DeviceID? = nil,
                availability: DeviceAccessAvailability = .disabled, problem: String? = nil) {
        self.enabled = enabled; self.interface = interface; self.address = address; self.port = port
        self.boundEndpoint = boundEndpoint; self.deviceID = deviceID; self.availability = availability; self.problem = problem
    }
}
public struct InboundDevice: Equatable, Codable, Sendable, Identifiable {
    public var id: DeviceID { deviceID }
    public let deviceID: DeviceID
    public let label: String
    public let trusted: Bool
    public init(deviceID: DeviceID, label: String, trusted: Bool) { self.deviceID = deviceID; self.label = label; self.trusted = trusted }
}
public struct PairingApproval: Equatable, Codable, Sendable {
    public let attemptID: UUID
    public let peer: DeviceID
    public let label: String
    /// Remaining duration measured by the owning Host's monotonic clock at this snapshot.
    public let expiresInSeconds: TimeInterval
    public init(attemptID: UUID, peer: DeviceID, label: String, expiresInSeconds: TimeInterval) {
        self.attemptID = attemptID; self.peer = peer; self.label = label; self.expiresInSeconds = expiresInSeconds
    }
}
public struct DeviceControllerIdentity: Equatable, Codable, Sendable {
    public let deviceID: DeviceID?
    public let connectionID: UUID
    public let attachmentID: UUID
    public let epoch: UUID
    public init(deviceID: DeviceID?, connectionID: UUID, attachmentID: UUID, epoch: UUID) {
        self.deviceID = deviceID; self.connectionID = connectionID; self.attachmentID = attachmentID; self.epoch = epoch
    }
}
public struct DeviceControlApproval: Equatable, Codable, Sendable {
    public let request: ControlRequest
    public var currentControllerDevice: DeviceID? { currentController?.deviceID }
    public var hasLocalController: Bool { currentController != nil && currentController?.deviceID == nil }
    public let currentController: DeviceControllerIdentity?
    /// Remaining duration measured by the owning Host's monotonic clock at this snapshot.
    public let expiresInSeconds: TimeInterval
    public init(request: ControlRequest, currentController: DeviceControllerIdentity?, expiresInSeconds: TimeInterval) {
        self.request = request
        self.currentController = currentController; self.expiresInSeconds = expiresInSeconds
    }
}
/// Display-only roster of active remote controllers from the owning authority.
public struct ActiveDeviceController: Equatable, Codable, Sendable, Identifiable {
    public var id: UUID { identity.attachmentID }
    public let session: RemoteSessionReference
    public let identity: DeviceControllerIdentity
    public init(session: RemoteSessionReference, identity: DeviceControllerIdentity) {
        self.session = session; self.identity = identity
    }
}
public struct DeviceAccessStatus: Equatable, Codable, Sendable {
    public var sharing: LANSharingStatus
    public var inboundDevices: [InboundDevice]
    public var connectedDevices: [DeviceID]
    public var pendingPairing: PairingApproval?
    public var pendingControl: [DeviceControlApproval]
    public var activeControllers: [ActiveDeviceController]
    public init(sharing: LANSharingStatus, inboundDevices: [InboundDevice] = [], connectedDevices: [DeviceID] = [],
                pendingPairing: PairingApproval? = nil, pendingControl: [DeviceControlApproval] = [], activeControllers: [ActiveDeviceController] = []) {
        self.sharing = sharing; self.inboundDevices = inboundDevices; self.connectedDevices = connectedDevices
        self.pendingPairing = pendingPairing; self.pendingControl = pendingControl; self.activeControllers = activeControllers
    }
    private enum CodingKeys: String, CodingKey { case sharing, inboundDevices, connectedDevices, pendingPairing, pendingControl, activeControllers }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(sharing: try c.decode(LANSharingStatus.self, forKey: .sharing),
            inboundDevices: try c.decode([InboundDevice].self, forKey: .inboundDevices),
            connectedDevices: try c.decode([DeviceID].self, forKey: .connectedDevices),
            pendingPairing: try c.decodeIfPresent(PairingApproval.self, forKey: .pendingPairing),
            pendingControl: try c.decode([DeviceControlApproval].self, forKey: .pendingControl),
            activeControllers: try c.decodeIfPresent([ActiveDeviceController].self, forKey: .activeControllers) ?? [])
    }
}
public enum DeviceAdministrationError: Error, Equatable, Codable, Sendable { case unsupported, unavailable, busy, invalidSelection }

/// Local-owner result of one passive LAN sharing read. `owner` is the exact
/// already-connected `(hostID, generation)` that produced the value, so a
/// caller can drop a response whose owner changed while it was in flight.
/// This is a local client value, never a network operation.
public struct OwnedLANSharingStatus: Equatable, Sendable {
    public let owner: HostReference
    public let status: LANSharingStatus
    public init(owner: HostReference, status: LANSharingStatus) {
        self.owner = owner; self.status = status
    }
}

/// Local-owner snapshot of one exact Host owner's remote control authority.
/// `owner` is the runtime generation that produced the values, never the
/// directory's active pointer.
public struct RemoteControlStatus: Equatable, Codable, Sendable {
    public let owner: HostReference
    public let sharingEnabled: Bool
    public let pendingControl: [DeviceControlApproval]
    public let activeControllers: [ActiveDeviceController]

    public init(owner: HostReference, sharingEnabled: Bool,
                pendingControl: [DeviceControlApproval] = [],
                activeControllers: [ActiveDeviceController] = []) {
        self.owner = owner
        self.sharingEnabled = sharingEnabled
        self.pendingControl = pendingControl
        self.activeControllers = activeControllers
    }
}

/// Local-owner control administration and remote grant admission failures.
/// These values never carry authority; the Host rechecks live state.
public enum RemoteControlAccessError: Error, Equatable, Codable, Sendable {
    case unsupported
    case unavailable
    case denied
    case stale
    case expired
    case pending
    case capacity
    case readOnly
    case wrongOwner
}
