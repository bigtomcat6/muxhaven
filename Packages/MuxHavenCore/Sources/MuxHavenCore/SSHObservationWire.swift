import Foundation

/// Protocol between the local observation window and a remote, read-only helper.
///
/// The helper is a separate process on the SSH host. This contract deliberately
/// contains no attach, input, focus, resize or subscribe operation: the window
/// asks for a catalogue snapshot and up to ten viewport lines, serially.
public enum SSHObservationWire {
    /// Protocol version for this client/helper conversation (not a Host wire version).
    public static let version = 1
    /// The only background Host wire version this helper can observe.
    public static let supportedHostWireVersion = 1

    /// Same body bound as the Host's framed socket. Four header bytes are separate.
    public static let maximumBodyBytes = 1_048_576
    /// Requests older or further in the future than this are rejected.
    public static let maximumRequestAge: TimeInterval = 120
    /// A preview response never carries more than this many lines.
    public static let maximumPreviewLines = 10
    /// A single preview line is truncated after this many characters.
    public static let maximumPreviewLineLength = 1_024
    public static let maximumFailureDetailLength = 200

    /// A client waits for the previous response (or its deadline) before asking again.
    public static let pollInterval: TimeInterval = 2

    /// Strips control/format characters and bounds remote display text.
    static func displayText(_ raw: String, limit: Int) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: raw.unicodeScalars.filter {
            let category = $0.properties.generalCategory
            return category != .control && category != .format
        })
        return String(String(scalars).prefix(limit))
    }

    static func diagnosticName(_ raw: String) -> String {
        displayText(raw, limit: 64)
    }
}

public enum SSHObservationWireError: Error, Equatable, Sendable {
    case unsupportedVersion(Int)
    case unsupportedOperation(String)
    case malformedRequest(String)
    case malformedResponse(String)
    case malformedFrame
    case messageTooLarge(Int)
    case invalidPreviewLineCount(Int)
    case requestExpired
    case generationChanged
    case responseMismatch
}

// MARK: - Requests

/// A hello, catalogue snapshot or viewport preview. There is no subscribe request:
/// the client polls a finished frame every `SSHObservationWire.pollInterval` seconds.
public struct SSHObservationRequest: Equatable, Sendable {
    public let version: Int
    public let id: UUID
    /// Nil only for `hello`; otherwise the Host generation observed at handshake.
    public let generation: UUID?
    public let issuedAt: Date
    public let operation: Operation

    public init(
        id: UUID = UUID(), generation: UUID? = nil, issuedAt: Date = Date(),
        operation: Operation, version: Int = SSHObservationWire.version
    ) {
        self.version = version
        self.id = id
        self.generation = generation
        self.issuedAt = issuedAt
        self.operation = operation
    }

    public enum Operation: Equatable, Sendable {
        case hello
        case list
        /// `lines` must be in `1...SSHObservationWire.maximumPreviewLines`.
        case preview(TerminalSessionID, Int)

        public var isHello: Bool {
            if case .hello = self { return true }
            return false
        }
    }

    /// Structural validation shared by the helper and the client.
    public func validate(now: Date = Date()) throws {
        guard version == SSHObservationWire.version else {
            throw SSHObservationWireError.unsupportedVersion(version)
        }
        guard abs(now.timeIntervalSince(issuedAt)) <= SSHObservationWire.maximumRequestAge else {
            throw SSHObservationWireError.requestExpired
        }
        if operation.isHello {
            guard generation == nil else {
                throw SSHObservationWireError.malformedRequest("hello request carries a generation")
            }
        } else {
            guard generation != nil else {
                throw SSHObservationWireError.malformedRequest("generation is required")
            }
        }
        if case .preview(_, let lines) = operation {
            guard (1...SSHObservationWire.maximumPreviewLines).contains(lines) else {
                throw SSHObservationWireError.invalidPreviewLineCount(lines)
            }
        }
    }

    public static func hello(issuedAt: Date = Date()) -> Self {
        Self(issuedAt: issuedAt, operation: .hello)
    }

    public static func list(generation: UUID, issuedAt: Date = Date()) -> Self {
        Self(generation: generation, issuedAt: issuedAt, operation: .list)
    }

    public static func preview(
        _ session: TerminalSessionID, lines: Int = SSHObservationWire.maximumPreviewLines,
        generation: UUID, issuedAt: Date = Date()
    ) -> Self {
        Self(generation: generation, issuedAt: issuedAt, operation: .preview(session, lines))
    }

    /// Helper-side check against the Host generation observed at hello.
    public func validate(against expectedGeneration: UUID, now: Date = Date()) throws {
        try validate(now: now)
        guard !operation.isHello else { return }
        guard generation == expectedGeneration else {
            throw SSHObservationWireError.generationChanged
        }
    }
}

extension SSHObservationRequest: Codable {
    private enum CodingKeys: String, CodingKey {
        case version, id, generation, issuedAt, operation
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard version == SSHObservationWire.version else {
            throw SSHObservationWireError.unsupportedVersion(version)
        }
        let id = try container.decode(UUID.self, forKey: .id)
        let generation = try container.decodeIfPresent(UUID.self, forKey: .generation)
        let issuedAt = try container.decode(Date.self, forKey: .issuedAt)
        let operation = try container.decode(Operation.self, forKey: .operation)
        self.init(id: id, generation: generation, issuedAt: issuedAt,
                  operation: operation, version: version)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(generation, forKey: .generation)
        try container.encode(issuedAt, forKey: .issuedAt)
        try container.encode(operation, forKey: .operation)
    }
}

extension SSHObservationRequest.Operation: Codable {
    private enum CodingKeys: String, CodingKey {
        case hello, list, preview
    }

    private enum PreviewKeys: String, CodingKey {
        case session, lines
    }

    private struct RawKey: CodingKey {
        var stringValue: String
        var intValue: Int?
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { self.intValue = intValue; self.stringValue = String(intValue) }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: RawKey.self)
        guard container.allKeys.count == 1, let key = container.allKeys.first else {
            throw SSHObservationWireError.malformedRequest("operation")
        }
        switch key.stringValue {
        case "hello":
            self = .hello
        case "list":
            self = .list
        case "preview":
            let payload = try container.nestedContainer(keyedBy: PreviewKeys.self, forKey: key)
            let lines = try payload.decode(Int.self, forKey: .lines)
            guard (1...SSHObservationWire.maximumPreviewLines).contains(lines) else {
                throw SSHObservationWireError.invalidPreviewLineCount(lines)
            }
            self = .preview(try payload.decode(TerminalSessionID.self, forKey: .session), lines)
        default:
            throw SSHObservationWireError.unsupportedOperation(
                SSHObservationWire.diagnosticName(key.stringValue))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hello:
            try container.encode([String: String](), forKey: .hello)
        case .list:
            try container.encode([String: String](), forKey: .list)
        case .preview(let session, let lines):
            var payload = container.nestedContainer(keyedBy: PreviewKeys.self, forKey: .preview)
            try payload.encode(session, forKey: .session)
            try payload.encode(lines, forKey: .lines)
        }
    }
}

// MARK: - Responses

/// The helper echoes the request id, and the Host generation when it has one.
public struct SSHObservationResponse: Equatable, Sendable {
    public let version: Int
    public let id: UUID
    /// Nil only when a failure arrives before the helper observed a Host generation.
    public let generation: UUID?
    public let body: Body

    public init(id: UUID, generation: UUID?, body: Body,
                version: Int = SSHObservationWire.version) {
        self.version = version
        self.id = id
        self.generation = generation
        self.body = body
    }

    public enum Body: Equatable, Sendable {
        case hello(SSHObservationHello)
        case sessions([SSHObservationSession])
        case preview(SSHObservationPreview)
        case failure(SSHObservationFailure)
    }

    /// Fails on a wrong id, stale protocol, or a successful reply for another
    /// generation/operation. A failure replies as long as the id matches, so the
    /// client can render the typed reason even after a Host restart.
    public func correlates(with request: SSHObservationRequest) throws {
        guard version == SSHObservationWire.version else {
            throw SSHObservationWireError.unsupportedVersion(version)
        }
        guard id == request.id else {
            throw SSHObservationWireError.responseMismatch
        }
        if case .failure = body { return }
        switch request.operation {
        case .hello:
            guard case .hello = body, generation != nil else {
                throw SSHObservationWireError.responseMismatch
            }
        case .list:
            guard case .sessions = body else {
                throw SSHObservationWireError.responseMismatch
            }
            guard let generation, generation == request.generation else {
                throw SSHObservationWireError.generationChanged
            }
        case .preview:
            guard case .preview = body else {
                throw SSHObservationWireError.responseMismatch
            }
            guard let generation, generation == request.generation else {
                throw SSHObservationWireError.generationChanged
            }
        }
    }
}

extension SSHObservationResponse: Codable {
    private enum CodingKeys: String, CodingKey {
        case version, id, generation, body
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard version == SSHObservationWire.version else {
            throw SSHObservationWireError.unsupportedVersion(version)
        }
        let id = try container.decode(UUID.self, forKey: .id)
        let generation = try container.decodeIfPresent(UUID.self, forKey: .generation)
        let body = try container.decode(Body.self, forKey: .body)
        self.init(id: id, generation: generation, body: body, version: version)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(generation, forKey: .generation)
        try container.encode(body, forKey: .body)
    }
}

extension SSHObservationResponse.Body: Codable {
    private enum CodingKeys: String, CodingKey {
        case hello, sessions, preview, failure
    }

    private struct RawKey: CodingKey {
        var stringValue: String
        var intValue: Int?
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { self.intValue = intValue; self.stringValue = String(intValue) }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: RawKey.self)
        guard container.allKeys.count == 1, let key = container.allKeys.first else {
            throw SSHObservationWireError.malformedResponse("body")
        }
        switch key.stringValue {
        case "hello":
            self = .hello(try container.decode(SSHObservationHello.self, forKey: key))
        case "sessions":
            self = .sessions(try container.decode([SSHObservationSession].self, forKey: key))
        case "preview":
            self = .preview(try container.decode(SSHObservationPreview.self, forKey: key))
        case "failure":
            self = .failure(try container.decode(SSHObservationFailure.self, forKey: key))
        default:
            throw SSHObservationWireError.unsupportedOperation(
                "response." + SSHObservationWire.diagnosticName(key.stringValue))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hello(let hello):
            try container.encode(hello, forKey: .hello)
        case .sessions(let sessions):
            try container.encode(sessions, forKey: .sessions)
        case .preview(let preview):
            try container.encode(preview, forKey: .preview)
        case .failure(let failure):
            try container.encode(failure, forKey: .failure)
        }
    }
}

/// Host provenance the window may show. No filesystem, environment or launch data.
public struct SSHObservationHello: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let hostWireVersion: Int
    public let hostID: UUID
    public let hostVersion: String?
    public let hostBuild: String?
    public let statusRevision: Int?
    public let previewLineLimit: Int

    public init(
        protocolVersion: Int = SSHObservationWire.version,
        hostWireVersion: Int,
        hostID: UUID,
        hostVersion: String? = nil,
        hostBuild: String? = nil,
        statusRevision: Int? = nil,
        previewLineLimit: Int = SSHObservationWire.maximumPreviewLines
    ) {
        self.protocolVersion = protocolVersion
        self.hostWireVersion = hostWireVersion
        self.hostID = hostID
        self.hostVersion = hostVersion
        self.hostBuild = hostBuild
        self.statusRevision = statusRevision
        self.previewLineLimit = previewLineLimit
    }

    public var supportsReliableStatus: Bool {
        (statusRevision ?? 0) >= RuntimeBuildIdentity.currentStatusRevision
    }

    /// Stable codes the window can localize without parsing remote text.
    public var isCompatible: Bool {
        protocolVersion == SSHObservationWire.version
            && hostWireVersion == SSHObservationWire.supportedHostWireVersion
    }
}

public struct SSHObservationFailure: Codable, Equatable, Sendable {
    public enum Code: String, Codable, Equatable, Sendable, CaseIterable {
        case unsupportedVersion
        case unsupportedOperation
        case malformedRequest
        case requestExpired
        case generationChanged
        case unknownSession
        case hostUnavailable
        case hostRejected
        case previewUnavailable
        case protocolViolation
    }

    public let code: Code
    /// Short adapter note; never terminal text, launch environment or credentials.
    public let detail: String?

    public init(code: Code, detail: String? = nil) {
        self.code = code
        if let detail {
            let cleaned = SSHObservationWire.displayText(detail, limit: SSHObservationWire.maximumFailureDetailLength)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            self.detail = cleaned.isEmpty ? nil : cleaned
        } else {
            self.detail = nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case code, detail
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode(String.self, forKey: .code)
        guard let code = Code(rawValue: raw) else {
            throw SSHObservationWireError.unsupportedOperation(
                "failure." + SSHObservationWire.diagnosticName(raw))
        }
        self.init(code: code, detail: try container.decodeIfPresent(String.self, forKey: .detail))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(code, forKey: .code)
        try container.encodeIfPresent(detail, forKey: .detail)
    }
}

// MARK: - Catalogue and preview

/// UI-safe projection of a Host `TerminalSession`.
///
/// Intentionally omits launch environments, OpenCode configuration paths,
/// resume contexts, record identities and local read state. The helper maps
/// `TerminalSession` through `init(_:)`; clients only receive these fields.
public struct SSHObservationSession: Identifiable, Codable, Equatable, Sendable {
    /// Read-only attention summary; no request identities or navigation capability.
    public struct Attention: Codable, Equatable, Sendable {
        public let since: Date
        public let confirmed: Bool
    }

    public let id: TerminalSessionID
    public let title: String
    public let workingDirectory: String
    public let harness: HarnessKind
    public let process: TerminalProcessState
    public let activity: HarnessActivity?
    public let attention: Attention?
    public let customName: String?
    public let pinned: Bool
    public let usesOpenCodeBackground: Bool
    public let createdAt: Date
    public let lastActivityAt: Date

    public init(_ session: TerminalSession) {
        id = session.id
        title = session.title
        workingDirectory = session.workingDirectory
        harness = session.harness
        process = session.process
        activity = session.activity
        if let state = session.openCodeAttention, let oldest = state.oldest {
            attention = Attention(since: oldest.firstObservedAt,
                                  confirmed: state.complete && state.navigationAvailable)
        } else {
            attention = nil
        }
        customName = session.metadata?.customName
        pinned = session.metadata?.pinned ?? false
        usesOpenCodeBackground = session.usesOpenCodeBackground
        createdAt = session.createdAt
        lastActivityAt = session.lastActivityAt
    }

    public var statusLabel: StatusLabel {
        if process.isLive, let attention {
            return attention.confirmed
                ? .waiting(since: attention.since, stale: false)
                : .waitingUnconfirmed(since: attention.since)
        }
        return StatusLabel.label(for: activity)
    }
}

/// At most ten sanitized viewport lines. Decoding more is a protocol violation.
public struct SSHObservationPreview: Equatable, Sendable {
    public let lines: [String]

    /// Convenience for the helper: keeps the bottom-most ten lines and sanitizes each.
    public init(lines: [String]) {
        self.lines = Array(lines.suffix(SSHObservationWire.maximumPreviewLines)).map {
            SSHObservationWire.displayText($0, limit: SSHObservationWire.maximumPreviewLineLength)
        }
    }

    public init(validatingLines lines: [String]) throws {
        guard lines.count <= SSHObservationWire.maximumPreviewLines else {
            throw SSHObservationWireError.invalidPreviewLineCount(lines.count)
        }
        self.init(lines: lines)
    }
}

extension SSHObservationPreview: Codable {
    private enum CodingKeys: String, CodingKey {
        case lines
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(validatingLines: container.decode([String].self, forKey: .lines))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(lines, forKey: .lines)
    }
}

// MARK: - Framing

/// Four-byte big-endian body length followed by JSON, matching the Host socket style.
public enum SSHObservationFraming {
    public static let headerBytes = 4

    public static func encode<T: Encodable>(_ message: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = try encoder.encode(message)
        guard body.count <= SSHObservationWire.maximumBodyBytes else {
            throw SSHObservationWireError.messageTooLarge(body.count)
        }
        return try header(forBodyCount: body.count) + body
    }

    public static func decode<T: Decodable>(_ type: T.Type, from frame: Data) throws -> T {
        guard frame.count >= headerBytes else {
            throw SSHObservationWireError.malformedFrame
        }
        let length = try bodyLength(fromHeader: Data(frame.prefix(headerBytes)))
        guard frame.count == headerBytes + length else {
            throw SSHObservationWireError.malformedFrame
        }
        let body = Data(frame.dropFirst(headerBytes))
        return try JSONDecoder().decode(type, from: body)
    }

    public static func header(forBodyCount count: Int) throws -> Data {
        guard count > 0 else { throw SSHObservationWireError.malformedFrame }
        guard count <= SSHObservationWire.maximumBodyBytes else {
            throw SSHObservationWireError.messageTooLarge(count)
        }
        var size = UInt32(count).bigEndian
        return Data(bytes: &size, count: headerBytes)
    }

    public static func bodyLength(fromHeader header: Data) throws -> Int {
        guard header.count == headerBytes else {
            throw SSHObservationWireError.malformedFrame
        }
        let length = Int(header.withUnsafeBytes {
            UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))
        })
        guard length > 0 else { throw SSHObservationWireError.malformedFrame }
        guard length <= SSHObservationWire.maximumBodyBytes else {
            throw SSHObservationWireError.messageTooLarge(length)
        }
        return length
    }
}
