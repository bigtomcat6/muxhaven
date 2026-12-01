#if canImport(Darwin)
import Foundation
import MuxHavenCore

/// Read-only adapter between the SSH observation wire and one already-running Host.
///
/// It sends only `hello`, `list` and `preview`, generates every Host request id
/// itself, binds every later request to the generation observed at hello, and
/// only previews session ids returned by its own most recent list. It never
/// attaches, subscribes, opens a catalogue or starts/ensures a Host.
public enum HostReadOnlyBridgeError: Error, Equatable, Sendable {
    case unsupportedHostWireVersion(Int)
    case incompatibleHost
    case hostUnavailable
    case notConnected
    case requestTimedOut
    case generationChanged
    case unknownSession
    case previewUnavailable
    case hostRejected
    case protocolViolation
}

extension HostReadOnlyBridgeError {
    /// Stable wire failure presented to the SSH observation client.
    public var observationFailure: SSHObservationFailure {
        switch self {
        case .unsupportedHostWireVersion:
            .init(code: .unsupportedVersion, detail: "The Host wire version is not supported")
        case .incompatibleHost:
            .init(code: .protocolViolation, detail: "The Host hello was not compatible")
        case .hostUnavailable, .notConnected:
            .init(code: .hostUnavailable)
        case .requestTimedOut:
            .init(code: .hostUnavailable, detail: "The read-only Host request timed out")
        case .generationChanged:
            .init(code: .generationChanged)
        case .unknownSession:
            .init(code: .unknownSession)
        case .previewUnavailable:
            .init(code: .previewUnavailable)
        case .hostRejected:
            .init(code: .hostRejected)
        case .protocolViolation:
            .init(code: .protocolViolation)
        }
    }
}

public actor HostReadOnlyBridge {
    /// The helper only observes the running production deployment.
    public static let defaultNamespace = HostDeploymentNamespace.production

    private let paths: HostServicePaths
    private let requestDeadline: Duration
    private var channel: HostRPCChannel?
    private var hostHello: HostHello?
    private var generation: UUID?
    private var seenSessions: Set<TerminalSessionID> = []
    private var closed = false
    private var inFlight = false

    public init(paths: HostServicePaths, requestDeadline: Duration = .seconds(8)) {
        self.paths = paths
        self.requestDeadline = requestDeadline
    }

    /// The Host generation learned at hello; nil before a successful handshake.
    public var hostGeneration: UUID? { generation }

    /// Typed whitelist boundary. External ids and generations never become Host requests.
    public func respond(to request: SSHObservationRequest) async -> SSHObservationResponse {
        let body: SSHObservationResponse.Body
        do {
            try request.validate()
            if !request.operation.isHello {
                guard let generation else { throw HostReadOnlyBridgeError.notConnected }
                try request.validate(against: generation)
            }
            switch request.operation {
            case .hello: body = .hello(try await handshake())
            case .list: body = .sessions(try await list())
            case .preview(let id, let lines): body = .preview(try await preview(id, lines: lines))
            }
        } catch let error as HostReadOnlyBridgeError {
            body = .failure(error.observationFailure)
        } catch let error as SSHObservationWireError {
            let code: SSHObservationFailure.Code
            switch error {
            case .generationChanged: code = .generationChanged
            case .requestExpired: code = .requestExpired
            case .unsupportedVersion: code = .unsupportedVersion
            default: code = .malformedRequest
            }
            body = .failure(.init(code: code))
        } catch {
            body = .failure(.init(code: .hostUnavailable))
        }
        return SSHObservationResponse(id: request.id, generation: generation, body: body)
    }

    /// Connects without ensuring or starting a Host and returns safe provenance.
    public func handshake() async throws -> SSHObservationHello {
        if let hostHello, generation != nil {
            _ = try connected()
            return Self.summary(of: hostHello)
        }
        let connection = try open()
        let response = try await boundedRequest(HostRequest(operation: .hello(HostHello.version)),
                                                on: connection)
        do {
            guard case .hello(let hello) = response.body else {
                if case .failure = response.body { throw HostReadOnlyBridgeError.hostRejected }
                throw HostReadOnlyBridgeError.incompatibleHost
            }
            guard hello.version == SSHObservationWire.supportedHostWireVersion else {
                throw HostReadOnlyBridgeError.unsupportedHostWireVersion(hello.version)
            }
            guard response.generation == hello.generation else {
                throw HostReadOnlyBridgeError.generationChanged
            }
            hostHello = hello
            generation = hello.generation
            return Self.summary(of: hello)
        } catch {
            connection.close()
            channel = nil
            throw error
        }
    }

    /// Catalogue snapshot. Replaces the preview allowlist with this response's ids.
    public func list() async throws -> [SSHObservationSession] {
        let (connection, generation) = try connected()
        let response = try await boundedRequest(
            HostRequest(generation: generation, operation: .list), on: connection)
        guard case .sessions(let sessions, _) = try checked(response, generation: generation) else {
            throw HostReadOnlyBridgeError.protocolViolation
        }
        seenSessions = Set(sessions.map(\.id))
        return sessions.map { SSHObservationSession($0) }
    }

    /// At most ten viewport lines for a session observed by this bridge.
    public func preview(_ id: TerminalSessionID, lines: Int) async throws -> SSHObservationPreview {
        guard (1...SSHObservationWire.maximumPreviewLines).contains(lines) else {
            throw HostReadOnlyBridgeError.protocolViolation
        }
        guard seenSessions.contains(id) else { throw HostReadOnlyBridgeError.unknownSession }
        let (connection, generation) = try connected()
        let response = try await boundedRequest(
            HostRequest(generation: generation, operation: .preview(id, lines)), on: connection)
        guard case .preview(let text) = try checked(response, generation: generation) else {
            throw HostReadOnlyBridgeError.protocolViolation
        }
        guard text.count <= lines else { throw HostReadOnlyBridgeError.protocolViolation }
        do { return try SSHObservationPreview(validatingLines: text) }
        catch { throw HostReadOnlyBridgeError.protocolViolation }
    }

    /// Closes only this helper's Host socket. Terminals and other clients stay intact.
    public func close() {
        closed = true
        channel?.close()
        channel = nil
        hostHello = nil
        generation = nil
        seenSessions.removeAll()
    }

    private static func summary(of hello: HostHello) -> SSHObservationHello {
        SSHObservationHello(
            hostWireVersion: hello.version,
            hostID: hello.hostID,
            hostVersion: hello.buildIdentity?.version,
            hostBuild: hello.buildIdentity?.build,
            statusRevision: hello.buildIdentity?.statusRevision)
    }

    private func connected() throws -> (HostRPCChannel, UUID) {
        guard !closed else { throw HostReadOnlyBridgeError.notConnected }
        guard let channel, !channel.isClosed, let generation else {
            throw HostReadOnlyBridgeError.hostUnavailable
        }
        return (channel, generation)
    }

    private func open() throws -> HostRPCChannel {
        guard !closed else { throw HostReadOnlyBridgeError.notConnected }
        if let channel, !channel.isClosed { return channel }
        do {
            let opened = try HostRPCChannel(paths: paths)
            channel = opened
            return opened
        } catch {
            throw HostReadOnlyBridgeError.hostUnavailable
        }
    }

    private func checked(_ response: HostResponse, generation: UUID) throws -> HostResponse.Body {
        guard response.generation == generation else {
            throw HostReadOnlyBridgeError.generationChanged
        }
        if case .failure = response.body { throw HostReadOnlyBridgeError.hostRejected }
        return response.body
    }

    /// One in-flight request with a hard deadline. A timeout closes the socket
    /// instead of reconnecting, so a slow Host never accumulates requests.
    private func boundedRequest(_ request: HostRequest,
                                on channel: HostRPCChannel) async throws -> HostResponse {
        guard !inFlight else { throw HostReadOnlyBridgeError.protocolViolation }
        inFlight = true
        defer { inFlight = false }
        let deadline = requestDeadline
        do {
            let response = try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: HostResponse.self) { group in
                    group.addTask { try await channel.request(request) }
                    group.addTask {
                        try await Task.sleep(for: deadline)
                        // Close before the task group drains the non-cancellable RPC waiter.
                        channel.close()
                        throw HostReadOnlyBridgeError.requestTimedOut
                    }
                    guard let response = try await group.next() else {
                        throw HostReadOnlyBridgeError.hostUnavailable
                    }
                    group.cancelAll()
                    return response
                }
            } onCancel: {
                channel.close()
            }
            guard response.id == request.id else { throw HostReadOnlyBridgeError.protocolViolation }
            return response
        } catch let error as HostReadOnlyBridgeError {
            channel.close()
            self.channel = nil
            throw error
        } catch {
            channel.close()
            self.channel = nil
            throw HostReadOnlyBridgeError.hostUnavailable
        }
    }
}
#endif
