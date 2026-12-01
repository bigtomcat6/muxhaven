import Foundation

public enum OpenCodeTabUnread: String, Codable, Sendable { case activity, error }
public enum OpenCodeTabPresentationMode: String, Codable, Sendable { case native, preparing, external }

public enum OpenCodeNativeRoute: Equatable, Sendable, Codable {
    case home, session(HarnessSessionID), other
    private enum Keys: String, CodingKey { case type, sessionID }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "home": self = .home
        case "session": self = .session(HarnessSessionID(try c.decode(String.self, forKey: .sessionID)))
        case "other": self = .other
        default: throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown native route")
        }
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .home: try c.encode("home", forKey: .type)
        case .other: try c.encode("other", forKey: .type)
        case .session(let id): try c.encode("session", forKey: .type); try c.encode(id.rawValue, forKey: .sessionID)
        }
    }
}

public struct OpenCodeNativeTab: Codable, Equatable, Sendable {
    public var sessionID: HarnessSessionID
    public var title: String
    public var active: Bool
    public var busy: Bool
    public var attention: Bool
    public var unread: OpenCodeTabUnread?
    public init(sessionID: HarnessSessionID, title: String, active: Bool, busy: Bool, attention: Bool, unread: OpenCodeTabUnread? = nil) {
        self.sessionID = sessionID
        self.title = title
        self.active = active
        self.busy = busy
        self.attention = attention
        self.unread = unread
    }
    private enum Keys: String, CodingKey { case sessionID, title, active, busy, attention, unread }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        sessionID = HarnessSessionID(try c.decode(String.self, forKey: .sessionID))
        title = try c.decode(String.self, forKey: .title)
        active = try c.decode(Bool.self, forKey: .active)
        busy = try c.decode(Bool.self, forKey: .busy)
        attention = try c.decode(Bool.self, forKey: .attention)
        unread = try c.decodeIfPresent(OpenCodeTabUnread.self, forKey: .unread)
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(sessionID.rawValue, forKey: .sessionID); try c.encode(title, forKey: .title)
        try c.encode(active, forKey: .active); try c.encode(busy, forKey: .busy)
        try c.encode(attention, forKey: .attention); try c.encodeIfPresent(unread, forKey: .unread)
    }
}

public struct OpenCodeNativeTabsSnapshot: Codable, Equatable, Sendable {
    public var layoutGeneration: UInt64
    public var enabled: Bool
    public var route: OpenCodeNativeRoute
    public var tabs: [OpenCodeNativeTab]
    public var canCreate: Bool
    public var canReopen: Bool
    public var complete: Bool
    public init(layoutGeneration: UInt64, enabled: Bool, route: OpenCodeNativeRoute, tabs: [OpenCodeNativeTab], canCreate: Bool, canReopen: Bool, complete: Bool) {
        self.layoutGeneration = layoutGeneration
        self.enabled = enabled
        self.route = route
        self.tabs = tabs
        self.canCreate = canCreate
        self.canReopen = canReopen
        self.complete = complete
    }
}

public struct OpenCodeNativeTabsState: Codable, Equatable, Sendable {
    public var bridgeID: UUID
    public var reportSequence: UInt64
    public var snapshot: OpenCodeNativeTabsSnapshot
    public var controlsAvailable: Bool
    public var presentation: OpenCodeTabPresentationMode
    public init(bridgeID: UUID, reportSequence: UInt64, snapshot: OpenCodeNativeTabsSnapshot, controlsAvailable: Bool, presentation: OpenCodeTabPresentationMode) {
        self.bridgeID = bridgeID
        self.reportSequence = reportSequence
        self.snapshot = snapshot
        self.controlsAvailable = controlsAvailable
        self.presentation = presentation
    }
}

public enum OpenCodeTabTitle {
    /// Preserve graphemes (including ZWJ emoji), but remove terminal and bidi controls.
    public static func sanitize(_ value: String) -> String {
        let scalars = value.unicodeScalars.filter {
            let v = $0.value
            return v >= 32 && !(127...159).contains(v) && !(0x202A...0x202E).contains(v)
                && !(0x2066...0x2069).contains(v)
        }
        var result = "", bytes = 0
        for character in String(String.UnicodeScalarView(scalars)) {
            let count = String(character).utf8.count
            guard bytes + count <= 256 else { break }
            result.append(character); bytes += count
        }
        return result
    }
}
