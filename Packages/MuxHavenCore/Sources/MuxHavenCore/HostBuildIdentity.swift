import Foundation

public enum HostBuildIdentityError: Error, Equatable, Sendable {
    case invalidKey
}

/// SHA-256 identity of the Host service/hook input manifest, independent of a
/// desktop version, Git checkout, runtime generation or signing receipt.
public struct HostBuildKey: Codable, Hashable, Sendable {
    public let rawValue: String

    public init(rawValue: String) throws {
        guard rawValue.utf8.count == 64,
              rawValue.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw HostBuildIdentityError.invalidKey }
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        try self.init(rawValue: decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// The immutable input identity stored in a support app's own host-build.json.
public struct HostBuildIdentity: Codable, Equatable, Sendable {
    public let key: HostBuildKey
    public let inputsSchema: Int

    public init(key: HostBuildKey, inputsSchema: Int) {
        self.key = key
        self.inputsSchema = inputsSchema
    }
}
