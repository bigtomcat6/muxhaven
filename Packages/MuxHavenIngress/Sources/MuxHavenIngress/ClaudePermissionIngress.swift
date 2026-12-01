import Foundation
import MuxHavenCore
#if canImport(Darwin)
import Darwin
import Security
#endif

/// Narrow, helper-owned transport for one Claude `PermissionRequest` admission.
/// It is deliberately separate from the fire-and-forget status socket: the Host
/// keeps the peer's write side open so it can acknowledge admission and later
/// deliver the user's decision. Frames are newline-delimited JSON.
public enum ClaudePermissionIngress {
    public static let version = 1
    /// End-to-end budget Claude waits for one permission hook, including process
    /// launch before the helper can read its monotonic clock. The Host's peer
    /// admission bound uses this value; the helper uses `admissionWorkTimeout`.
    public static let admissionTimeout: Duration = .milliseconds(250)
    /// Measured quiet-machine launch costs about 6–9 ms before the helper arms
    /// its deadline. Reserve 25 ms so launch plus an exhausted in-process budget
    /// still returns control inside the user-visible 250 ms with margin.
    public static let processLaunchReserve: Duration = .milliseconds(25)
    /// The helper's post-launch share of `admissionTimeout`: stdin, status
    /// forwarding and admission all fit here, and the watchdog cannot outlive it.
    public static let admissionWorkTimeout: Duration = admissionTimeout - processLaunchReserve
    /// Once a valid `accepted` acknowledgment arrives, the Host owns the human decision wait.
    public static let humanTimeout: Duration = .seconds(30)
    /// A Stop continuation is never a human decision: the Host either has one
    /// queued item or it does not. Keep the post-ACK wait short.
    public static let stopContinuationTimeout: Duration = .seconds(1)
    /// The Host's launch-pinned process identity. The managed Host launch supplies
    /// it explicitly; an ambient shell value must never be inherited.
    public static let hostIdentityEnvironmentKey = "MUXHAVEN_CLAUDE_PERMISSION_HOST_IDENTITY"

    /// Encodes this process's full kernel audit token and verified loaded CDHash
    /// for the Host to pin in each managed launch environment. Returns nil when
    /// the platform cannot prove both values; callers must then keep the GUI
    /// prompt instead of attempting a weaker substitute.
    public static func localHostIdentity() -> String? {
        #if canImport(Darwin)
        guard let token = hostAuditToken(), let hash = loadedCodeDirectoryHash() else { return nil }
        return ClaudePermissionHostIdentity(auditToken: token, codeDirectoryHash: hash).encoded
        #else
        return nil
        #endif
    }


    public struct Request: Codable, Equatable, Sendable {
        public let version: Int
        public let requestID: UUID
        /// The same status envelope already forwarded on the ordinary status socket.
        public let envelope: StatusIngressMessage
        /// The current launch's agent-messaging credential. It is required only
        /// for a `Stop` continuation: the permission path leaves it nil, so the
        /// existing PermissionRequest decision contract and frame shape are
        /// unchanged. A Stop without the exact launch credential is silent.
        public let launchCredential: String?

        public init(version: Int = ClaudePermissionIngress.version, requestID: UUID,
                    envelope: StatusIngressMessage, launchCredential: String? = nil) {
            self.version = version
            self.requestID = requestID
            self.envelope = envelope
            self.launchCredential = launchCredential
        }

        public var isValidLaunchCredential: Bool {
            guard let launchCredential else { return false }
            return !launchCredential.isEmpty && launchCredential.utf8.count <= 512
                && launchCredential.rangeOfCharacter(from: .controlCharacters) == nil
        }
    }

    public struct Reply: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Equatable, Sendable {
            case accepted
            case allow
            case deny
            case stop
            case unavailable
        }

        public let version: Int
        public let requestID: UUID
        public let kind: Kind
        /// Present exactly for `.stop`; a Stop hook continuation reason.
        public let continuation: StopContinuation?

        public init(version: Int = ClaudePermissionIngress.version, requestID: UUID, kind: Kind,
                    continuation: StopContinuation? = nil) {
            self.version = version
            self.requestID = requestID
            self.kind = kind
            self.continuation = continuation
        }
    }

    /// Typed Stop continuation shared by the Host FIFO owner and the CLI. The
    /// CLI wraps it in Claude's exact Stop hook output; no other event may emit
    /// this shape.
    public struct StopContinuation: Codable, Equatable, Sendable {
        public static let maximumReasonBytes = 8_192
        public let reason: String

        public init(reason: String) {
            self.reason = reason
        }

        public var isValid: Bool {
            !reason.isEmpty && reason.utf8.count <= Self.maximumReasonBytes
                && !reason.utf8.contains(0)
                && !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        /// Exact Claude Code Stop continuation schema.
        public var hookOutput: Data? {
            guard isValid,
                  let data = try? JSONSerialization.data(
                    withJSONObject: ["decision": "block", "reason": reason],
                    options: [.sortedKeys]) else { return nil }
            return data
        }
    }

    /// The permission endpoint is a sibling of the terminal's status socket, so
    /// both remain inside the existing private runtime directory.
    public static func socketURL(statusSocketURL: URL) -> URL {
        statusSocketURL.deletingLastPathComponent().appendingPathComponent("permission.sock")
    }
}

#if canImport(Darwin)
/// `v1:<64 hex audit-token bytes>:<40 hex canonical CDHash bytes>`.
private struct ClaudePermissionHostIdentity: Equatable {
    let auditToken: Data
    let codeDirectoryHash: Data

    init(auditToken: Data, codeDirectoryHash: Data) {
        self.auditToken = auditToken
        self.codeDirectoryHash = codeDirectoryHash
    }

    init?(encoded: String) {
        guard encoded.utf8.count <= 256 else { return nil }
        let parts = encoded.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "v1",
              let token = Self.bytes(fromHex: parts[1]),
              token.count == MemoryLayout<audit_token_t>.size,
              let hash = Self.bytes(fromHex: parts[2]), hash.count == 20 else { return nil }
        self.auditToken = token
        self.codeDirectoryHash = hash
    }

    var encoded: String {
        "v1:" + Self.hex(auditToken) + ":" + Self.hex(codeDirectoryHash)
    }

    private static func bytes(fromHex text: Substring) -> Data? {
        guard text.count % 2 == 0 else { return nil }
        var bytes = Data()
        bytes.reserveCapacity(text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

/// Full `TASK_AUDIT_TOKEN` of this process, not a PID lookup. PID reuse is
/// excluded by the audit token's pidversion.
private func hostAuditToken() -> Data? {
    var token = audit_token_t()
    var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &token) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { return nil }
    return withUnsafeBytes(of: token) { Data($0) }
}

/// Canonical 20-byte CDHash Security uses for requirement matching. A
/// 32-byte SHA-256 value is reduced to its first 20 bytes.
private func canonicalCodeDirectoryHash(_ code: SecCode) -> Data? {
    var staticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
    var information: CFDictionary?
    guard SecCodeCopySigningInformation(staticCode,
                                        SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
          let dictionary = information as? [String: Any],
          let unique = dictionary[kSecCodeInfoUnique as String] as? Data,
          unique.count == 20 || unique.count == 32 else { return nil }
    return Data(unique.prefix(20))
}

private func loadedCodeDirectoryHash() -> Data? {
    var code: SecCode?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
          SecCodeCheckValidity(code, [], nil) == errSecSuccess else { return nil }
    return canonicalCodeDirectoryHash(code)
}

/// Verifies the connected peer's exact kernel audit token and its dynamic
/// SecCode CDHash. A failure closes the socket before any hook payload is sent.
private func verifyPeer(_ fd: Int32,
                           expected: ClaudePermissionHostIdentity) throws(StatusIngressError) {
    var token = audit_token_t()
    var size = socklen_t(MemoryLayout<audit_token_t>.size)
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
          size == MemoryLayout<audit_token_t>.size else { throw .socketFailure(EACCES) }
    let tokenData = withUnsafeBytes(of: token) { Data($0) }
    guard tokenData == expected.auditToken else { throw .socketFailure(EACCES) }
    var code: SecCode?
    let attributes = [kSecGuestAttributeAudit as String: tokenData] as CFDictionary
    guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
          SecCodeCheckValidity(code, [], nil) == errSecSuccess,
          let hash = canonicalCodeDirectoryHash(code), hash == expected.codeDirectoryHash else {
        throw .socketFailure(EACCES)
    }
}
#endif

/// Client side of `ClaudePermissionIngress`. Every transport or protocol failure
/// returns `nil`: the helper must stay silent and let Claude ask in its own UI.
public enum ClaudePermissionIngressClient {
    /// Sends one newline-terminated request and keeps its write side open until
    /// the decision, then expects an `accepted` ACK before any verdict. Returns
    /// only `allow` or `deny`. `humanTimeout` is measured from the accepted ACK;
    /// `onAccepted` runs synchronously only after a verified ACK within the
    /// caller's deadline, which covers stdin, status forwarding, and admission.
    public static func decide(_ request: ClaudePermissionIngress.Request, to socketURL: URL,
                              expectedHostIdentity: String,
                              until admissionDeadline: ContinuousClock.Instant,
                              humanTimeout: Duration = ClaudePermissionIngress.humanTimeout,
                              onAccepted: () -> Void = {})
        -> ClaudePermissionIngress.Reply.Kind? {
        guard request.version == ClaudePermissionIngress.version else { return nil }
        #if canImport(Darwin)
        guard ContinuousClock.now < admissionDeadline,
              let expected = ClaudePermissionHostIdentity(encoded: expectedHostIdentity) else { return nil }
        return try? exchange(request, to: socketURL, expected: expected, final: .decision,
                             until: admissionDeadline, finalTimeout: humanTimeout,
                             onAccepted: onAccepted)?.kind
        #else
        return nil
        #endif
    }

    /// Sends one Stop envelope and expects a bounded `.stop` continuation after
    /// the same `accepted` admission. Every failure returns nil so Claude's
    /// normal stop path is unchanged.
    public static func stopContinuation(_ request: ClaudePermissionIngress.Request, to socketURL: URL,
                                        expectedHostIdentity: String,
                                        until admissionDeadline: ContinuousClock.Instant,
                                        continuationTimeout: Duration = ClaudePermissionIngress.stopContinuationTimeout,
                                        onAccepted: () -> Void = {})
        -> ClaudePermissionIngress.StopContinuation? {
        guard request.version == ClaudePermissionIngress.version else { return nil }
        #if canImport(Darwin)
        guard ContinuousClock.now < admissionDeadline,
              let expected = ClaudePermissionHostIdentity(encoded: expectedHostIdentity) else { return nil }
        return try? exchange(request, to: socketURL, expected: expected, final: .stop,
                             until: admissionDeadline, finalTimeout: continuationTimeout,
                             onAccepted: onAccepted)?.continuation
        #else
        return nil
        #endif
    }

    #if canImport(Darwin)
    private enum Final: Equatable, Sendable {
        case decision
        case stop
    }

    private static let maximumReplyBytes = 4_096

    private static func exchange(_ request: ClaudePermissionIngress.Request, to socketURL: URL,
                                 expected: ClaudePermissionHostIdentity, final: Final,
                                 until admissionDeadline: ContinuousClock.Instant,
                                 finalTimeout: Duration, onAccepted: () -> Void) throws(StatusIngressError) -> ClaudePermissionIngress.Reply? {
        let encoded: Data
        do { encoded = try JSONEncoder().encode(request) } catch { throw .socketFailure(EINVAL) }
        guard encoded.count < StatusIngressMessage.maximumEncodedBytes else { throw .messageTooLarge }
        let bytes = encoded + Data([0x0A])
        _ = try IngressSocket.address(socketURL)
        let directory = try IngressDirectory(socketURL.deletingLastPathComponent(), create: false)
        let path = directory.url.appendingPathComponent(socketURL.lastPathComponent)
        var address = try IngressSocket.address(path)
        guard let info = directory.socketInfo(path.lastPathComponent), info.st_mode & S_IFMT == S_IFSOCK,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600 else { throw .socketFailure(ENOENT) }
        try IngressSocket.checkDeadline(admissionDeadline)
        let fd = try IngressSocket.make()
        defer { close(fd) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            guard errno == EINPROGRESS || errno == EAGAIN || errno == EINTR else { throw .socketFailure(errno) }
            try IngressSocket.wait(fd, events: Int16(POLLOUT), deadline: admissionDeadline)
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout.size(ofValue: error))
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 else { throw .socketFailure(errno) }
            guard error == 0 else { throw .socketFailure(error) }
        }
        // The endpoint is inside the terminal's private runtime. Reject another
        // local user before sending any hook payload, exactly like the status path.
        guard IngressSocket.isOwner(fd) else { throw .socketFailure(EACCES) }
        guard let current = directory.socketInfo(path.lastPathComponent), current.st_dev == info.st_dev,
              current.st_ino == info.st_ino, current.st_mode == info.st_mode else { throw .socketFailure(EACCES) }
        // The kernel audit token and verified CDHash must match the Host's pinned
        // identity before one byte of the hook payload is sent.
        try IngressSocket.checkDeadline(admissionDeadline)
        try verifyPeer(fd, expected: expected)
        var offset = 0
        while offset < bytes.count {
            try IngressSocket.checkDeadline(admissionDeadline)
            let sent = bytes.withUnsafeBytes {
                Darwin.send(fd, $0.baseAddress!.advanced(by: offset), $0.count - offset, 0)
            }
            if sent > 0 { offset += sent }
            else if sent < 0 && errno == EINTR { continue }
            else if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                try IngressSocket.wait(fd, events: Int16(POLLOUT), deadline: admissionDeadline)
            } else { throw .socketFailure(sent == 0 ? EPIPE : errno) }
        }
        // The newline terminates the request. Keep this write side open until the
        // decision or exit; the Host later observes EOF without needing it to parse.
        return try replies(fd, request: request, expected: expected, final: final,
                           until: admissionDeadline, finalTimeout: finalTimeout, onAccepted: onAccepted)
    }

    private static func replies(_ fd: Int32, request: ClaudePermissionIngress.Request,
                                expected: ClaudePermissionHostIdentity, final: Final,
                                until admissionDeadline: ContinuousClock.Instant,
                                finalTimeout: Duration, onAccepted: () -> Void) throws(StatusIngressError) -> ClaudePermissionIngress.Reply? {
        // Re-verify before accepting an ACK or verdict from the same connected peer.
        try IngressSocket.checkDeadline(admissionDeadline)
        try verifyPeer(fd, expected: expected)
        var deadline = admissionDeadline
        var accepted = false
        var buffer = Data(), chunk = [UInt8](repeating: 0, count: 1_024)
        while true {
            try IngressSocket.checkDeadline(deadline)
            // A single read may legally contain the ACK and the later verdict.
            while let newline = buffer.firstIndex(of: 0x0A) {
                let frame = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                let reply: ClaudePermissionIngress.Reply
                do { reply = try JSONDecoder().decode(ClaudePermissionIngress.Reply.self, from: frame) }
                catch { throw .socketFailure(EINVAL) }
                guard reply.version == request.version, reply.requestID == request.requestID else {
                    throw .socketFailure(EINVAL)
                }
                // Poll readiness and JSON decoding can race the deadline.
                let now = ContinuousClock.now
                guard now < deadline else { throw .timedOut }
                switch (accepted, reply.kind) {
                case (false, .accepted):
                    accepted = true
                    // Only a valid ACK starts the fixed final-reply budget.
                    deadline = now + finalTimeout
                    onAccepted()
                case (true, .allow), (true, .deny):
                    guard final == .decision else { throw .socketFailure(EINVAL) }
                    return reply
                case (true, .stop):
                    guard final == .stop, let continuation = reply.continuation,
                          continuation.isValid else { throw .socketFailure(EINVAL) }
                    return reply
                default:
                    throw .socketFailure(EINVAL)
                }
            }
            try IngressSocket.wait(fd, events: Int16(POLLIN), deadline: deadline)
            let count = recv(fd, &chunk, chunk.count, 0)
            if count > 0 {
                guard buffer.count + count <= maximumReplyBytes else { throw .messageTooLarge }
                buffer.append(contentsOf: chunk.prefix(count))
            } else if count == 0 {
                // EOF before a verdict is a host failure, not a silent approval.
                throw .socketFailure(EPIPE)
            } else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK {
                throw .socketFailure(errno)
            }
        }
    }
    #endif
}
