import Foundation

public enum RemoteContractError: Error, Equatable, Sendable {
    case invalidPin, invalidEndpoint, localScopeRequired, invalidLabel, invalidInvitation
    case unsupportedVersion, invalidPayload
}

/// SHA-256 of canonical DER SubjectPublicKeyInfo; never a certificate or raw EC key hash.
public struct DeviceID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let spkiSHA256: Data
    public var fingerprint: String { spkiSHA256.map { String(format: "%02x", $0) }.joined() }
    public var description: String { fingerprint }

    public init(spkiSHA256: Data) throws {
        guard spkiSHA256.count == 32 else { throw RemoteContractError.invalidPin }
        self.spkiSHA256 = spkiSHA256
    }

    private enum CodingKeys: String, CodingKey { case spkiSHA256 }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(spkiSHA256: values.decode(Data.self, forKey: .spkiSHA256))
    }
}

/// Numeric unicast connection information. Scope belongs to the machine resolving the endpoint.
public struct LANEndpoint: Hashable, Codable, Sendable {
    public let address: String
    public let port: UInt16
    public let scope: String?
    public var requiresScope: Bool { Self.ipv6(address).map { $0[0] & 0xffc0 == 0xfe80 } ?? false }

    public init(address: String, port: UInt16, scope: String?) throws {
        guard port > 0, address.utf8.count <= 45 else { throw RemoteContractError.invalidEndpoint }
        if let bytes = Self.ipv4(address) {
            guard Self.isUnicastIPv4(bytes), scope == nil else { throw RemoteContractError.invalidEndpoint }
        } else if let words = Self.ipv6(address) {
            guard words.contains(where: { $0 != 0 }), words[0] & 0xff00 != 0xff00 else { throw RemoteContractError.invalidEndpoint }
            // IPv4-mapped (including hex spelling) must obey the same unicast policy.
            if words.prefix(5).allSatisfy({ $0 == 0 }), words[5] == 0xffff {
                let bytes = [UInt8(words[6] >> 8), UInt8(words[6] & 0xff), UInt8(words[7] >> 8), UInt8(words[7] & 0xff)]
                guard Self.isUnicastIPv4(bytes) else { throw RemoteContractError.invalidEndpoint }
            }
            if words[0] & 0xffc0 == 0xfe80 {
                guard let scope, Self.validScope(scope) else { throw RemoteContractError.localScopeRequired }
            } else if scope != nil { throw RemoteContractError.invalidEndpoint }
        } else { throw RemoteContractError.invalidEndpoint }
        self.address = address; self.port = port; self.scope = scope
    }

    /// Invitation scopes identify the other Mac's interface. Always obtain a local selection.
    public func connectingEndpoint(localScope: String?) throws -> LANEndpoint {
        if requiresScope, localScope == nil { throw RemoteContractError.localScopeRequired }
        return try LANEndpoint(address: address, port: port, scope: requiresScope ? localScope : nil)
    }

    private enum CodingKeys: String, CodingKey { case address, port, scope }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(address: values.decode(String.self, forKey: .address), port: values.decode(UInt16.self, forKey: .port), scope: values.decodeIfPresent(String.self, forKey: .scope))
    }

    private static func isUnicastIPv4(_ bytes: [UInt8]) -> Bool {
        bytes[0] > 0 && bytes[0] < 224
    }

    private static func validScope(_ scope: String) -> Bool {
        guard !scope.isEmpty, scope.utf8.count <= 64 else { return false }
        if scope.utf8.allSatisfy({ (48...57).contains($0) }) {
            return UInt32(scope).map { $0 > 0 } ?? false
        }
        return scope.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 45 || $0 == 46
        }
    }

    private static func ipv4(_ value: String) -> [UInt8]? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.utf8.allSatisfy({ (48...57).contains($0) }),
                  part.count == 1 || part.first != "0", let byte = UInt8(part) else { return nil }
            bytes.append(byte)
        }
        return bytes
    }

    private static func ipv6(_ value: String) -> [UInt16]? {
        guard value.contains(":"), value.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) || $0 == 58 || $0 == 46 }) else { return nil }
        let halves = value.components(separatedBy: "::")
        guard halves.count <= 2 else { return nil }
        func words(_ half: String, allowsIPv4: Bool) -> [UInt16]? {
            if half.isEmpty { return [] }
            let parts = half.split(separator: ":", omittingEmptySubsequences: false)
            var result: [UInt16] = []
            for (index, part) in parts.enumerated() {
                if part.contains(".") {
                    guard allowsIPv4, index == parts.count - 1, let bytes = ipv4(String(part)) else { return nil }
                    result += [UInt16(bytes[0]) << 8 | UInt16(bytes[1]), UInt16(bytes[2]) << 8 | UInt16(bytes[3])]
                } else {
                    guard !part.isEmpty, part.count <= 4, let word = UInt16(part, radix: 16) else { return nil }
                    result.append(word)
                }
            }
            return result
        }
        guard let left = words(halves[0], allowsIPv4: halves.count == 1) else { return nil }
        if halves.count == 1 { return left.count == 8 ? left : nil }
        guard let right = words(halves[1], allowsIPv4: true), left.count + right.count < 8 else { return nil }
        return left + Array(repeating: 0, count: 8 - left.count - right.count) + right
    }
}

public enum SavedDeviceState: String, Codable, Sendable { case pending, paired }

/// Outbound saved trust only. A paired state does not authorize inbound access on this Mac.
public struct SavedDevice: Identifiable, Equatable, Codable, Sendable {
    public var id: DeviceID { deviceID }
    public let deviceID: DeviceID
    public let confirmedHostID: UUID?
    public var hostID: UUID? { confirmedHostID }
    public let label: String
    public let endpoint: LANEndpoint
    public let state: SavedDeviceState

    public init(deviceID: DeviceID, confirmedHostID: UUID?, label: String, endpoint: LANEndpoint, state: SavedDeviceState) throws {
        try validateRemoteLabel(label)
        self.deviceID = deviceID; self.confirmedHostID = confirmedHostID; self.label = label
        self.endpoint = endpoint; self.state = state
    }
    public func updatingEndpoint(_ endpoint: LANEndpoint) throws -> SavedDevice {
        try SavedDevice(deviceID: deviceID, confirmedHostID: confirmedHostID, label: label, endpoint: endpoint, state: state)
    }
    private enum CodingKeys: String, CodingKey { case deviceID, confirmedHostID, label, endpoint, state }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(deviceID: values.decode(DeviceID.self, forKey: .deviceID), confirmedHostID: values.decodeIfPresent(UUID.self, forKey: .confirmedHostID), label: values.decode(String.self, forKey: .label), endpoint: values.decode(LANEndpoint.self, forKey: .endpoint), state: values.decode(SavedDeviceState.self, forKey: .state))
    }
}

/// Transfer only through a trusted user-operated channel. Secret is sent only inside pinned TLS.
/// The issuing Host owns the 120-second monotonic expiry; no peer wall-clock deadline is trusted.
public struct PairingInvitation: Equatable, Codable, Sendable {
    public let version: Int
    public let deviceID: DeviceID
    public let pairingEndpoint: LANEndpoint
    public let serviceEndpoint: LANEndpoint
    public let secret: Data

    public init(version: Int = 1, deviceID: DeviceID, pairingEndpoint: LANEndpoint, serviceEndpoint: LANEndpoint, secret: Data) throws {
        guard version == 1, secret.count == 32 else { throw RemoteContractError.invalidInvitation }
        self.version = version; self.deviceID = deviceID; self.pairingEndpoint = pairingEndpoint
        self.serviceEndpoint = serviceEndpoint; self.secret = secret
    }
    private enum CodingKeys: String, CodingKey { case version, deviceID, pairingEndpoint, serviceEndpoint, secret }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(version: values.decode(Int.self, forKey: .version), deviceID: values.decode(DeviceID.self, forKey: .deviceID), pairingEndpoint: values.decode(LANEndpoint.self, forKey: .pairingEndpoint), serviceEndpoint: values.decode(LANEndpoint.self, forKey: .serviceEndpoint), secret: values.decode(Data.self, forKey: .secret))
    }
}

func validateRemoteLabel(_ value: String) throws {
    guard value.utf8.count <= RemoteProtocolLimits.maximumLabelBytes else { throw RemoteContractError.invalidLabel }
}
