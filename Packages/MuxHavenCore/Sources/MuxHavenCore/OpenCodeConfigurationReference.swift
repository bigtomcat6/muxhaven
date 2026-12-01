import Foundation

/// A named reference to an original configuration file; never contains its contents.
public struct OpenCodeConfigurationReference: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var path: String

    public init(id: UUID = UUID(), name: String, path: String) {
        self.id = id
        self.name = name
        self.path = path
    }
}
