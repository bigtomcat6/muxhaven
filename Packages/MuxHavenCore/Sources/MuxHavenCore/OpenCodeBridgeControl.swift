import Foundation
import CoreFoundation

public enum OpenCodeTabError: String, Error, Codable, Sendable {
    case unsupported, unavailable, staleTarget, readOnly, cancelled, unconfirmed
}
public enum OpenCodeTabDisposition: String, Codable, Sendable { case confirmed, staleTarget, unavailable, cancelled }

public enum OpenCodeTabOperation: Equatable, Codable, Sendable {
    case select(HarnessSessionID), focusAttention(OpenCodeAttentionNavigation), new, close(HarnessSessionID)
    case move(sessionID: HarnessSessionID, before: HarnessSessionID?), reopen
    /// Opens a session that is not already a native tab; used when a GUI surface becomes a TUI.
    case open(HarnessSessionID)
    private enum Keys: String, CodingKey { case type, sessionID, before, navigation }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "select": self = .select(.init(try c.decode(String.self, forKey: .sessionID)))
        case "open": self = .open(.init(try c.decode(String.self, forKey: .sessionID)))
        case "close": self = .close(.init(try c.decode(String.self, forKey: .sessionID)))
        case "move": self = .move(sessionID: .init(try c.decode(String.self, forKey: .sessionID)),
            before: try c.decodeIfPresent(String.self, forKey: .before).map(HarnessSessionID.init))
        case "focusAttention": self = .focusAttention(try c.decode(OpenCodeAttentionNavigation.self, forKey: .navigation))
        case "new": self = .new
        case "reopen": self = .reopen
        default: throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown tab operation")
        }
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .select(let id): try c.encode("select", forKey: .type); try c.encode(id.rawValue, forKey: .sessionID)
        case .open(let id): try c.encode("open", forKey: .type); try c.encode(id.rawValue, forKey: .sessionID)
        case .close(let id): try c.encode("close", forKey: .type); try c.encode(id.rawValue, forKey: .sessionID)
        case .move(let id, let before):
            try c.encode("move", forKey: .type); try c.encode(id.rawValue, forKey: .sessionID)
            try c.encodeIfPresent(before?.rawValue, forKey: .before)
        case .focusAttention(let nav): try c.encode("focusAttention", forKey: .type); try c.encode(nav, forKey: .navigation)
        case .new: try c.encode("new", forKey: .type)
        case .reopen: try c.encode("reopen", forKey: .type)
        }
    }
}

public struct OpenCodeTabCommand: Codable, Equatable, Sendable {
    public var id: UUID
    public var bridgeID: UUID
    public var layoutGeneration: UInt64
    public var sequence: UInt64
    public var operation: OpenCodeTabOperation
    public init(id: UUID, bridgeID: UUID, layoutGeneration: UInt64, sequence: UInt64, operation: OpenCodeTabOperation) {
        self.id = id
        self.bridgeID = bridgeID
        self.layoutGeneration = layoutGeneration
        self.sequence = sequence
        self.operation = operation
    }
}

public struct OpenCodeTabReceipt: Codable, Equatable, Sendable {
    public var commandID: UUID
    public var bridgeID: UUID
    public var sequence: UInt64
    public var disposition: OpenCodeTabDisposition
    public var observedReportSequence: UInt64?
    public init(commandID: UUID, bridgeID: UUID, sequence: UInt64, disposition: OpenCodeTabDisposition, observedReportSequence: UInt64? = nil) {
        self.commandID = commandID
        self.bridgeID = bridgeID
        self.sequence = sequence
        self.disposition = disposition
        self.observedReportSequence = observedReportSequence
    }
}

public struct OpenCodeTabPresentationRequest: Codable, Equatable, Sendable {
    public var bridgeID: UUID
    public var layoutGeneration: UInt64
    public var presentationSequence: UInt64
    public var mode: OpenCodeTabPresentationMode
    public var expiresAtMilliseconds: Int64?
    public var outputFence: UUID?
    public init(bridgeID: UUID, layoutGeneration: UInt64, presentationSequence: UInt64, mode: OpenCodeTabPresentationMode, expiresAtMilliseconds: Int64? = nil, outputFence: UUID? = UUID()) {
        self.bridgeID = bridgeID
        self.layoutGeneration = layoutGeneration
        self.presentationSequence = presentationSequence
        self.mode = mode
        self.expiresAtMilliseconds = expiresAtMilliseconds
        self.outputFence = outputFence
    }
}

/// Private title control emitted after a rendered frame, consumed before UI title delivery.
/// The unpredictable token is authorized only by its pending presentation transaction.
public enum OpenCodeTabOutputFence {
    private static let prefix = "MuxHaven-OpenCode-Tabs:"
    public static func title(_ token: UUID) -> String { prefix + token.uuidString }
    public static func token(from title: String) -> UUID? {
        guard title.hasPrefix(prefix), title.utf8.count == prefix.utf8.count + 36 else { return nil }
        return UUID(uuidString: String(title.dropFirst(prefix.count)))
    }
}

public struct OpenCodeTabPresentationReceipt: Codable, Equatable, Sendable {
    public var bridgeID: UUID
    public var layoutGeneration: UInt64
    public var presentationSequence: UInt64
    public var restored: Bool
    public var hidden: Bool
    public init(bridgeID: UUID, layoutGeneration: UInt64, presentationSequence: UInt64, restored: Bool, hidden: Bool) {
        self.bridgeID = bridgeID
        self.layoutGeneration = layoutGeneration
        self.presentationSequence = presentationSequence
        self.restored = restored
        self.hidden = hidden
    }
}

public enum OpenCodeBridgeControlMessage: Equatable, Sendable {
    case hello(terminalID: TerminalSessionID, bridgeID: UUID, providerVersion: String, ownerPID: Int32)
    case welcome(bridgeID: UUID, reportRevision: Int, openCodeTabAttentionRevision: Int?, openCodeNativeTabsRevision: Int?)
    case command(OpenCodeTabCommand), cancel(commandID: UUID, sequence: UInt64), receipt(OpenCodeTabReceipt)
    case presentation(OpenCodeTabPresentationRequest), presentationReceipt(OpenCodeTabPresentationReceipt)

    public enum Sender: Sendable { case host, plugin }
    public func allowed(from sender: Sender) -> Bool {
        switch self {
        case .hello, .receipt, .presentationReceipt: sender == .plugin
        case .welcome, .command, .cancel, .presentation: sender == .host
        }
    }
}

public enum OpenCodeBridgeControlWire {
    public enum Invalid: Error { case frame, revision, message, identity }
    public static let maximumPayload = 4096

    public static func encode(_ message: OpenCodeBridgeControlMessage) throws -> Data {
        func object<T: Encodable>(_ value: T) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) }
        let type: String, body: Any
        switch message {
        case .hello(let terminal, let bridge, let version, let pid):
            type = "hello"; body = ["terminalID": terminal.rawValue.uuidString, "bridgeID": bridge.uuidString,
                "providerVersion": version, "ownerPID": pid] as [String: Any]
        case .welcome(let bridge, let revision, let attention, let tabs):
            type = "welcome"
            var fields: [String: Any] = ["bridgeID": bridge.uuidString, "reportRevision": revision]
            if let attention { fields["openCodeTabAttentionRevision"] = attention }
            if let tabs { fields["openCodeNativeTabsRevision"] = tabs }
            body = fields
        case .command(let command): type = "command"; body = try object(command)
        case .cancel(let id, let sequence): type = "cancel"; body = ["commandID": id.uuidString, "sequence": sequence] as [String: Any]
        case .receipt(let receipt): type = "receipt"; body = try object(receipt)
        case .presentation(let request): type = "presentation"; body = try object(request)
        case .presentationReceipt(let receipt): type = "presentationReceipt"; body = try object(receipt)
        }
        let payload = try JSONSerialization.data(withJSONObject: flatten(["revision": 1, "type": type, "body": body]), options: [.sortedKeys])
        _ = try decode(payload)
        let count = UInt32(payload.count)
        return Data([UInt8(count >> 24), UInt8((count >> 16) & 255), UInt8((count >> 8) & 255), UInt8(count & 255)]) + payload
    }

    public static func decode(_ payload: Data) throws -> OpenCodeBridgeControlMessage {
        guard !payload.isEmpty, payload.count <= maximumPayload else { throw Invalid.frame }
        guard let envelope = try JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let revision = envelope["revision"] as? Int, revision == 1 else { throw Invalid.revision }
        guard let type = envelope["type"] as? String, let body = envelope["body"] as? [String: Any] else { throw Invalid.message }
        func string(_ key: String) throws -> String {
            guard let s = body[key] as? String, validIdentity(s) else { throw Invalid.identity }; return s
        }
        func uuid(_ key: String) throws -> UUID {
            guard let id = UUID(uuidString: try string(key)) else { throw Invalid.identity }; return id
        }
        func unsigned(_ key: String) throws -> UInt64 {
            guard let n = body[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  n.doubleValue >= 0, n.doubleValue.rounded(.down) == n.doubleValue,
                  let value = UInt64(n.stringValue) else { throw Invalid.message }; return value
        }
        func value<T: Decodable>(_ t: T.Type) throws -> T {
            try JSONDecoder().decode(t, from: JSONSerialization.data(withJSONObject: wrapIdentities(body)))
        }
        switch type {
        case "hello":
            let pid = try unsigned("ownerPID")
            guard pid > 0, pid <= Int32.max else { throw Invalid.identity }
            return .hello(terminalID: .init(try uuid("terminalID")), bridgeID: try uuid("bridgeID"),
                providerVersion: try string("providerVersion"), ownerPID: Int32(pid))
        case "welcome":
            guard let revision = body["reportRevision"] as? Int else { throw Invalid.message }
            return .welcome(bridgeID: try uuid("bridgeID"), reportRevision: revision,
                openCodeTabAttentionRevision: body["openCodeTabAttentionRevision"] as? Int,
                openCodeNativeTabsRevision: body["openCodeNativeTabsRevision"] as? Int)
        case "command": return .command(try value(OpenCodeTabCommand.self))
        case "cancel": return .cancel(commandID: try uuid("commandID"), sequence: try unsigned("sequence"))
        case "receipt": return .receipt(try value(OpenCodeTabReceipt.self))
        case "presentation": return .presentation(try value(OpenCodeTabPresentationRequest.self))
        case "presentationReceipt": return .presentationReceipt(try value(OpenCodeTabPresentationReceipt.self))
        default: throw Invalid.message
        }
    }

    private static func validIdentity(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 512 && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
    // This private transport uses plain IDs, while existing catalogue IDs retain their Codable wrapper.
    private static func flatten(_ value: Any) -> Any {
        if let object = value as? [String: Any] {
            if object.count == 1, let raw = object["rawValue"] { return raw }
            return object.mapValues(flatten)
        }
        if let array = value as? [Any] { return array.map(flatten) }
        return value
    }
    private static func wrapIdentities(_ value: Any, key: String? = nil) -> Any {
        if let object = value as? [String: Any] {
            return object.mapValues { $0 }.reduce(into: [String: Any]()) { result, entry in
                // Only attention keys use the legacy HarnessSessionID encoding; operations encode plain IDs.
                result[entry.key] = entry.key == "key" ? wrapAttentionKey(entry.value) : wrapIdentities(entry.value)
            }
        }
        if let array = value as? [Any] { return array.map { wrapIdentities($0) } }
        return value
    }
    private static func wrapAttentionKey(_ value: Any) -> Any {
        guard var object = value as? [String: Any] else { return value }
        if let session = object["sessionID"] as? String { object["sessionID"] = ["rawValue": session] }
        return object
    }
}
