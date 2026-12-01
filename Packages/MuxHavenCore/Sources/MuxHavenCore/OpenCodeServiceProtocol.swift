import Foundation

public struct OpenCodeServiceLaunch: Codable, Hashable, Sendable {
    public let terminalID: TerminalSessionID
    public let bridgeID: UUID
    public init(terminalID: TerminalSessionID, bridgeID: UUID) { self.terminalID = terminalID; self.bridgeID = bridgeID }
    private enum CodingKeys: String, CodingKey { case terminalID, bridgeID }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        terminalID = TerminalSessionID(try c.decode(UUID.self, forKey: .terminalID))
        bridgeID = try c.decode(UUID.self, forKey: .bridgeID)
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(terminalID.rawValue, forKey: .terminalID); try c.encode(bridgeID, forKey: .bridgeID)
    }
}

public struct OpenCodeServiceAuthorization: Codable, Equatable, Sendable {
    public let hostGeneration: UUID
    public let token: UUID
    public init(hostGeneration: UUID, token: UUID) { self.hostGeneration = hostGeneration; self.token = token }
}

public struct OpenCodeServiceAcquire: Codable, Equatable, Sendable {
    public let hostGeneration: UUID
    public let launch: OpenCodeServiceLaunch
    public let authorization: UUID
    public let executablePath: String
    public let reportedVersion: String
    public let workingDirectory: String
    public let environment: [String: String]
    public init(hostGeneration: UUID, launch: OpenCodeServiceLaunch, authorization: UUID, executablePath: String,
                reportedVersion: String, workingDirectory: String, environment: [String: String]) {
        self.hostGeneration = hostGeneration; self.launch = launch; self.authorization = authorization
        self.executablePath = executablePath; self.reportedVersion = reportedVersion
        self.workingDirectory = workingDirectory; self.environment = environment
    }
}

public struct OpenCodeServiceTicket: Codable, Hashable, Sendable {
    public let hostGeneration: UUID
    public let serviceGeneration: UUID
    public let leaseID: UUID
    public let launch: OpenCodeServiceLaunch
    public init(hostGeneration: UUID, serviceGeneration: UUID, leaseID: UUID, launch: OpenCodeServiceLaunch) {
        self.hostGeneration = hostGeneration; self.serviceGeneration = serviceGeneration; self.leaseID = leaseID; self.launch = launch
    }
}

/// Credentials travel only over the private broker channel at the verified exec boundary.
public struct OpenCodeServiceEndpoint: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let url: URL
    public let password: String
    public init(url: URL, password: String) { self.url = url; self.password = password }
    public var description: String { "OpenCodeServiceEndpoint(<private>)" }
    public var debugDescription: String { description }
}

public enum OpenCodeServiceError: String, Codable, Error, Sendable {
    case unsupported, invalidRequest, unavailable, startupTimedOut, wrongGeneration, cancelled, cleanupUnconfirmed
}

public struct OpenCodeServiceRequest: Codable, Equatable, Sendable {
    public let id: UUID
    public let operation: Operation
    public enum Operation: Equatable, Sendable {
        case acquire(OpenCodeServiceAcquire), awaitReady(OpenCodeServiceTicket), bind(OpenCodeServiceTicket), release(OpenCodeServiceTicket), cancel(UUID)
    }
    public init(id: UUID = UUID(), operation: Operation) { self.id = id; self.operation = operation }
    private enum Keys: String, CodingKey { case revision, id, type, body }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        guard try c.decode(Int.self, forKey: .revision) == 1 else { throw OpenCodeServiceError.unsupported }
        id = try c.decode(UUID.self, forKey: .id)
        switch try c.decode(String.self, forKey: .type) {
        case "acquire": operation = .acquire(try c.decode(OpenCodeServiceAcquire.self, forKey: .body))
        case "awaitReady": operation = .awaitReady(try c.decode(OpenCodeServiceTicket.self, forKey: .body))
        case "bind": operation = .bind(try c.decode(OpenCodeServiceTicket.self, forKey: .body))
        case "release": operation = .release(try c.decode(OpenCodeServiceTicket.self, forKey: .body))
        case "cancel": operation = .cancel(try c.decode(UUID.self, forKey: .body))
        default: throw OpenCodeServiceError.unsupported
        }
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(1, forKey: .revision); try c.encode(id, forKey: .id)
        switch operation {
        case .acquire(let v): try c.encode("acquire", forKey: .type); try c.encode(v, forKey: .body)
        case .awaitReady(let v): try c.encode("awaitReady", forKey: .type); try c.encode(v, forKey: .body)
        case .bind(let v): try c.encode("bind", forKey: .type); try c.encode(v, forKey: .body)
        case .release(let v): try c.encode("release", forKey: .type); try c.encode(v, forKey: .body)
        case .cancel(let v): try c.encode("cancel", forKey: .type); try c.encode(v, forKey: .body)
        }
    }
}

public struct OpenCodeServiceResponse: Codable, Equatable, Sendable {
    public let id: UUID
    public let body: Body
    public enum Body: Equatable, Sendable {
        case reserved(OpenCodeServiceTicket), ready(OpenCodeServiceTicket, URL), bound(OpenCodeServiceTicket, OpenCodeServiceEndpoint)
        case released, failure(OpenCodeServiceError)
    }
    public init(id: UUID, body: Body) { self.id = id; self.body = body }
    private enum Keys: String, CodingKey { case revision, id, type, body }
    private struct Ready: Codable { let ticket: OpenCodeServiceTicket; let url: URL }
    private struct Bound: Codable { let ticket: OpenCodeServiceTicket; let endpoint: OpenCodeServiceEndpoint }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        guard try c.decode(Int.self, forKey: .revision) == 1 else { throw OpenCodeServiceError.unsupported }
        id = try c.decode(UUID.self, forKey: .id)
        switch try c.decode(String.self, forKey: .type) {
        case "reserved": body = .reserved(try c.decode(OpenCodeServiceTicket.self, forKey: .body))
        case "ready": let v = try c.decode(Ready.self, forKey: .body); body = .ready(v.ticket, v.url)
        case "bound": let v = try c.decode(Bound.self, forKey: .body); body = .bound(v.ticket, v.endpoint)
        case "released": guard try c.decode(Bool.self, forKey: .body) else { throw OpenCodeServiceError.invalidRequest }; body = .released
        case "failure": body = .failure(try c.decode(OpenCodeServiceError.self, forKey: .body))
        default: throw OpenCodeServiceError.unsupported
        }
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(1, forKey: .revision); try c.encode(id, forKey: .id)
        switch body {
        case .reserved(let v): try c.encode("reserved", forKey: .type); try c.encode(v, forKey: .body)
        case .ready(let t, let u): try c.encode("ready", forKey: .type); try c.encode(Ready(ticket: t, url: u), forKey: .body)
        case .bound(let t, let e): try c.encode("bound", forKey: .type); try c.encode(Bound(ticket: t, endpoint: e), forKey: .body)
        case .released: try c.encode("released", forKey: .type); try c.encode(true, forKey: .body)
        case .failure(let e): try c.encode("failure", forKey: .type); try c.encode(e, forKey: .body)
        }
    }
}

public enum OpenCodeServiceWire {
    public static let maximumEncodedBytes = 65_536
    public static func encodeRequest(_ value: OpenCodeServiceRequest) throws -> Data {
        try validate(value); return try frame(JSONEncoder().encode(value))
    }
    public static func encodeResponse(_ value: OpenCodeServiceResponse) throws -> Data {
        try validate(value); return try frame(JSONEncoder().encode(value))
    }
    public static func decodeRequest(_ payload: Data) throws -> OpenCodeServiceRequest {
        try check(payload); let v = try JSONDecoder().decode(OpenCodeServiceRequest.self, from: payload); try validate(v); return v
    }
    public static func decodeResponse(_ payload: Data) throws -> OpenCodeServiceResponse {
        try check(payload); let v = try JSONDecoder().decode(OpenCodeServiceResponse.self, from: payload); try validate(v); return v
    }
    public static func validateEndpointURL(_ url: URL) throws {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false), c.scheme == "http", c.host == "127.0.0.1",
              let port = c.port, (1...65535).contains(port), c.user == nil, c.password == nil,
              c.query == nil, c.fragment == nil, c.path.isEmpty || c.path == "/" else { throw OpenCodeServiceError.invalidRequest }
    }
    private static func check(_ bytes: Data) throws {
        guard !bytes.isEmpty, bytes.count <= maximumEncodedBytes else { throw OpenCodeServiceError.invalidRequest }
    }
    private static func frame(_ payload: Data) throws -> Data {
        try check(payload)
        let count = UInt32(payload.count)
        return Data([UInt8((count >> 24) & 255), UInt8((count >> 16) & 255), UInt8((count >> 8) & 255), UInt8(count & 255)]) + payload
    }
    private static func validate(_ request: OpenCodeServiceRequest) throws {
        if case .acquire(let a) = request.operation {
            guard OpenCodeLaunchProfile.v2_1_4.accepts(a.reportedVersion) else { throw OpenCodeServiceError.unsupported }
            for path in [a.executablePath, a.workingDirectory] {
                guard path.hasPrefix("/"), !path.utf8.contains(0), !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { throw OpenCodeServiceError.invalidRequest }
            }
            guard a.environment.allSatisfy({ !$0.key.isEmpty && !$0.key.contains("=") && !$0.key.utf8.contains(0) && !$0.value.utf8.contains(0) }) else { throw OpenCodeServiceError.invalidRequest }
        }
    }
    private static func validate(_ response: OpenCodeServiceResponse) throws {
        switch response.body {
        case .ready(_, let url): try validateEndpointURL(url)
        case .bound(_, let endpoint):
            try validateEndpointURL(endpoint.url)
            guard !endpoint.password.isEmpty, endpoint.password.utf8.count <= 256, !endpoint.password.utf8.contains(0) else { throw OpenCodeServiceError.invalidRequest }
        default: break
        }
    }
}
