import Foundation
import MuxHavenCore
#if canImport(Darwin)
import Darwin
#endif

public enum AgentMessagingClientError: Error, Equatable, Sendable {
    case unsupportedPlatform
    case invalidRequest
    /// No request was sent: the socket, private directory or peer is unavailable.
    case unavailable
    /// The Host answered with a different contract revision. This is an upgrade
    /// diagnostic, not a delivery result.
    case unsupportedVersion(received: Int)
    /// The complete request left this process but no valid reply arrived.
    /// Callers must not retry automatically.
    case outcomeUnknown
}

/// One versioned request/reply per connection. The client never retries, and
/// every failure after the request starts is reported as an unknown outcome.
public enum AgentMessagingClient {
    public static func send(_ request: AgentMessagingRequest, to socketURL: URL,
                            timeout: Duration = AgentMessagingProtocol.requestTimeout)
        throws(AgentMessagingClientError) -> AgentMessagingResponse {
        #if canImport(Darwin)
        guard request.isWellFormed else { throw .invalidRequest }
        guard socketURL.isFileURL, socketURL.path.hasPrefix("/"), !socketURL.path.utf8.contains(0),
              !socketURL.pathComponents.contains("."), !socketURL.pathComponents.contains(".."),
              !socketURL.lastPathComponent.isEmpty else { throw .invalidRequest }
        let encoded: Data
        do { encoded = try JSONEncoder().encode(request) } catch { throw .invalidRequest }
        guard encoded.count < AgentMessagingProtocol.maximumRequestBytes else { throw .invalidRequest }
        let frame = encoded + Data([0x0A])

        let directory: IngressDirectory
        do { directory = try IngressDirectory(socketURL.deletingLastPathComponent(), create: false) }
        catch { throw .unavailable }
        let path = directory.url.appendingPathComponent(socketURL.lastPathComponent)
        var address: sockaddr_un
        do { address = try IngressSocket.address(path) } catch { throw .invalidRequest }
        guard let identity = directory.socketInfo(path.lastPathComponent),
              identity.st_mode & S_IFMT == S_IFSOCK, identity.st_uid == geteuid(),
              identity.st_mode & 0o7777 == 0o600 else { throw .unavailable }
        let deadline = ContinuousClock.now + timeout
        guard ContinuousClock.now < deadline else { throw .unavailable }
        let fd: Int32
        do { fd = try IngressSocket.make() } catch { throw .unavailable }
        defer { close(fd) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            guard errno == EINPROGRESS || errno == EAGAIN || errno == EINTR else { throw .unavailable }
            do { try IngressSocket.wait(fd, events: Int16(POLLOUT), deadline: deadline) }
            catch { throw .unavailable }
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout.size(ofValue: error))
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else {
                throw .unavailable
            }
        }
        guard IngressSocket.isOwner(fd) else { throw .unavailable }
        guard let current = directory.socketInfo(path.lastPathComponent),
              current.st_dev == identity.st_dev, current.st_ino == identity.st_ino,
              current.st_mode == identity.st_mode else { throw .unavailable }

        var offset = 0
        var sentAny = false
        while offset < frame.count {
            do { try IngressSocket.checkDeadline(deadline) }
            catch { throw sentAny ? .outcomeUnknown : .unavailable }
            let sent = frame.withUnsafeBytes {
                Darwin.send(fd, $0.baseAddress!.advanced(by: offset), $0.count - offset, 0)
            }
            if sent > 0 {
                offset += sent
                sentAny = true
            } else if sent < 0 && errno == EINTR {
                continue
            } else if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                do { try IngressSocket.wait(fd, events: Int16(POLLOUT), deadline: deadline) }
                catch { throw sentAny ? .outcomeUnknown : .unavailable }
            } else {
                throw sentAny ? .outcomeUnknown : .unavailable
            }
        }
        // One request per connection: signal the end of our write side and keep
        // reading the reply. Only a complete request reaches this point.
        guard shutdown(fd, SHUT_WR) == 0 else { throw .outcomeUnknown }
        return try reply(from: fd, deadline: deadline)
        #else
        throw .unsupportedPlatform
        #endif
    }

    #if canImport(Darwin)
    private static func reply(from fd: Int32, deadline: ContinuousClock.Instant)
        throws(AgentMessagingClientError) -> AgentMessagingResponse {
        var buffer = Data(), chunk = [UInt8](repeating: 0, count: 4_096)
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let frame = Data(buffer[..<newline])
                let trailing = buffer[buffer.index(after: newline)...]
                guard trailing.allSatisfy({ $0 == 0x0A || $0 == 0x0D || $0 == 0x20 || $0 == 0x09 }) else {
                    throw .outcomeUnknown
                }
                return try decode(frame)
            }
            guard buffer.count <= AgentMessagingProtocol.maximumResponseBytes else { throw .outcomeUnknown }
            do { try IngressSocket.wait(fd, events: Int16(POLLIN), deadline: deadline) }
            catch { throw .outcomeUnknown }
            let count = recv(fd, &chunk, chunk.count, 0)
            if count > 0 {
                buffer.append(contentsOf: chunk.prefix(count))
            } else if count == 0 {
                // A response must be newline-terminated. EOF before a frame
                // leaves the delivery outcome unknown.
                throw .outcomeUnknown
            } else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK {
                throw .outcomeUnknown
            }
        }
    }

    private static func decode(_ frame: Data) throws(AgentMessagingClientError) -> AgentMessagingResponse {
        struct VersionProbe: Decodable { let version: Int }
        guard let probe = try? JSONDecoder().decode(VersionProbe.self, from: frame) else {
            throw .outcomeUnknown
        }
        guard probe.version == AgentMessagingProtocol.version else {
            throw .unsupportedVersion(received: probe.version)
        }
        guard let response = try? JSONDecoder().decode(AgentMessagingResponse.self, from: frame),
              response.isValid else {
            throw .outcomeUnknown
        }
        return response
    }
    #endif
}
