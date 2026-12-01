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
        /// The current launch's agent-messaging credential. A `Stop`
        /// continuation and any peer-only question/safe-permission admission
        /// require it. A Mac-viewer #111 permission still works without one, so
        /// the existing PermissionRequest decision contract and frame shape
        /// stay compatible. A request without the exact credential is silent.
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

    /// Exact validated Claude `AskUserQuestion` input. Only the observed shape
    /// is admitted: `questions`, each question's `header`/`options`/`multiSelect`,
    /// and an option's `label`/`description` plus an optional `preview`.
    public struct Question: Codable, Equatable, Sendable {
        public static let maximumQuestions = 4
        public static let maximumOptions = 4
        public static let minimumOptions = 2
        public static let maximumQuestionBytes = 4_096
        public static let maximumHeaderBytes = 256
        public static let maximumOptionLabelBytes = 512
        public static let maximumOptionDescriptionBytes = 4_096
        public static let maximumOptionPreviewBytes = 32_768

        public struct Option: Codable, Equatable, Sendable {
            public let label: String
            public let description: String
            public let preview: String?

            public init(label: String, description: String, preview: String?) {
                self.label = label
                self.description = description
                self.preview = preview
            }

            public var isValid: Bool {
                Question.isPrintable(label, maximumBytes: Question.maximumOptionLabelBytes)
                    && Question.isPrintable(description,
                                            maximumBytes: Question.maximumOptionDescriptionBytes)
                    && (preview.map {
                        $0.utf8.count <= Question.maximumOptionPreviewBytes && !$0.utf8.contains(0)
                    } ?? true)
            }

            /// Exact provider object. `preview` is omitted when it was absent.
            var providerObject: [String: Any] {
                var object: [String: Any] = ["label": label, "description": description]
                if let preview { object["preview"] = preview }
                return object
            }
        }

        public let question: String
        public let header: String
        public let options: [Option]
        public let multiSelect: Bool

        public init(question: String, header: String, options: [Option], multiSelect: Bool) {
            self.question = question
            self.header = header
            self.options = options
            self.multiSelect = multiSelect
        }

        public var isValid: Bool {
            Self.isPrintable(question, maximumBytes: Self.maximumQuestionBytes)
                && Self.isPrintable(header, maximumBytes: Self.maximumHeaderBytes)
                && (Self.minimumOptions...Self.maximumOptions).contains(options.count)
                && options.allSatisfy(\.isValid)
        }

        var providerObject: [String: Any] {
            [
                "question": question,
                "header": header,
                "options": options.map(\.providerObject),
                "multiSelect": multiSelect,
            ]
        }

        static func isPrintable(_ text: String, maximumBytes: Int) -> Bool {
            guard !text.isEmpty, text.utf8.count <= maximumBytes,
                  text.rangeOfCharacter(from: .controlCharacters) == nil,
                  text.rangeOfCharacter(from: .illegalCharacters) == nil else { return false }
            for scalar in text.unicodeScalars {
                let value = scalar.value
                if value == 0x061C || value == 0x2028 || value == 0x2029
                    || (0x200B...0x200F).contains(value)
                    || (0x202A...0x202E).contains(value)
                    || (0x2066...0x2069).contains(value)
                    || (0xFE00...0xFE0F).contains(value)
                    || value & 0xFFFF == 0xFFFE || value & 0xFFFF == 0xFFFF {
                    return false
                }
            }
            return true
        }
    }

    /// The full validated question array plus one answer per question, indexed
    /// in question order. Claude accepts only this full shape: an answers-only
    /// rewrite is rejected before the tool runs and `response` is output-only.
    public struct QuestionAnswers: Codable, Equatable, Sendable {
        /// A question allow is encoded as a normal allow with `questionAnswers`
        /// and this reply version. An older helper sees the version mismatch and
        /// fails open to the TUI instead of writing a plain allow without
        /// `updatedInput`.
        public static let replyVersion = 2
        public static let maximumAnswerBytes = 4_096
        public static let maximumTotalAnswerBytes = 16_384
        /// The read bound for one reply frame. It covers the validated questions
        /// (already inside a 64 KiB request), bounded answers and JSON overhead.
        public static let maximumReplyBytes = 131_072

        public let questions: [Question]
        public let answers: [String]

        public init?(questions: [Question], answers: [String]) {
            guard Self.validate(questions: questions, answers: answers) else { return nil }
            self.questions = questions
            self.answers = answers
        }

        private enum CodingKeys: String, CodingKey {
            case questions, answers
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let questions = try container.decode([Question].self, forKey: .questions)
            let answers = try container.decode([String].self, forKey: .answers)
            guard Self.validate(questions: questions, answers: answers) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .answers, in: container,
                    debugDescription: "incomplete questions or mismatched answers")
            }
            self.questions = questions
            self.answers = answers
        }

        public var isValid: Bool {
            Self.validate(questions: questions, answers: answers)
        }

        /// Answers keyed by the original question text, exactly as Claude expects.
        public var providerAnswers: [String: String] {
            Dictionary(uniqueKeysWithValues: zip(questions.map(\.question), answers))
        }

        /// Complete `PermissionRequest` allow output. Never emits `response`,
        /// `tool_use_id`, or an answers-only `updatedInput`.
        public var hookOutput: Data? {
            guard isValid else { return nil }
            let output: [String: Any] = [
                "hookSpecificOutput": [
                    "hookEventName": "PermissionRequest",
                    "decision": [
                        "behavior": "allow",
                        "updatedInput": [
                            "questions": questions.map(\.providerObject),
                            "answers": providerAnswers,
                        ],
                    ],
                ],
            ]
            return try? JSONSerialization.data(withJSONObject: output, options: [.sortedKeys])
        }

        private static func validate(questions: [Question], answers: [String]) -> Bool {
            guard (1...Question.maximumQuestions).contains(questions.count),
                  questions.allSatisfy(\.isValid),
                  Set(questions.map(\.question)).count == questions.count,
                  answers.count == questions.count,
                  answers.allSatisfy(isValidAnswer),
                  answers.reduce(0, { $0 + $1.utf8.count }) <= maximumTotalAnswerBytes else {
                return false
            }
            return true
        }

        private static func isValidAnswer(_ answer: String) -> Bool {
            guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  answer.utf8.count <= maximumAnswerBytes, !answer.utf8.contains(0) else { return false }
            let allowedControls = CharacterSet(charactersIn: "\n\t\r")
            return answer.rangeOfCharacter(from: .controlCharacters.subtracting(allowedControls)) == nil
                && answer.rangeOfCharacter(from: .illegalCharacters) == nil
                && !containsInvisibleFormatting(answer)
        }

        private static func containsInvisibleFormatting(_ text: String) -> Bool {
            for scalar in text.unicodeScalars {
                let value = scalar.value
                if value == 0x061C || value == 0x2028 || value == 0x2029
                    || (0x200B...0x200F).contains(value)
                    || (0x202A...0x202E).contains(value)
                    || (0x2066...0x2069).contains(value)
                    || (0xFE00...0xFE0F).contains(value)
                    || value & 0xFFFF == 0xFFFE || value & 0xFFFF == 0xFFFF {
                    return true
                }
            }
            return false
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
        /// Present only on an `.allow` with reply version 2; complete questions
        /// and answers for a Claude `AskUserQuestion` PermissionRequest.
        public let questionAnswers: QuestionAnswers?

        public init(version: Int = ClaudePermissionIngress.version, requestID: UUID, kind: Kind,
                    continuation: StopContinuation? = nil,
                    questionAnswers: QuestionAnswers? = nil) {
            self.version = version
            self.requestID = requestID
            self.kind = kind
            self.continuation = continuation
            self.questionAnswers = questionAnswers
        }

        /// A typed question answer is an allow carrying the full `updatedInput`.
        public var isQuestionAnswer: Bool {
            kind == .allow && questionAnswers != nil
        }

        /// The kind and its optional payload must agree; a decoder or writer must
        /// never accept a stripped or cross-wired reply.
        public var isValid: Bool {
            switch kind {
            case .accepted, .deny, .unavailable:
                return version == ClaudePermissionIngress.version
                    && continuation == nil && questionAnswers == nil
            case .allow:
                guard version == ClaudePermissionIngress.version || version == QuestionAnswers.replyVersion,
                      continuation == nil else { return false }
                guard let questionAnswers else { return version == ClaudePermissionIngress.version }
                return version == QuestionAnswers.replyVersion && questionAnswers.isValid
            case .stop:
                return version == ClaudePermissionIngress.version
                    && questionAnswers == nil && continuation?.isValid == true
            }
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
    /// only `allow` or `deny`. A typed question answer is not a plain permission
    /// verdict; use `reply` for the complete question/answer payload.
    public static func decide(_ request: ClaudePermissionIngress.Request, to socketURL: URL,
                              expectedHostIdentity: String,
                              until admissionDeadline: ContinuousClock.Instant,
                              humanTimeout: Duration = ClaudePermissionIngress.humanTimeout,
                              onAccepted: () -> Void = {})
        -> ClaudePermissionIngress.Reply.Kind? {
        guard let decision = ClaudePermissionIngressClient.reply(
            request, to: socketURL, expectedHostIdentity: expectedHostIdentity,
            until: admissionDeadline, humanTimeout: humanTimeout,
            onAccepted: onAccepted) else { return nil }
        if decision.kind == .deny { return .deny }
        if decision.kind == .allow, decision.questionAnswers == nil { return .allow }
        return nil
    }

    /// Same one-shot exchange as `decide`, but returns the complete validated
    /// reply so a Claude `AskUserQuestion` allow can carry its questions and
    /// answers. A typed answer is an `.allow` with `questionAnswers` and reply
    /// version 2; older helpers fail open on that version. Every transport or
    /// protocol failure stays nil.
    public static func reply(_ request: ClaudePermissionIngress.Request, to socketURL: URL,
                             expectedHostIdentity: String,
                             until admissionDeadline: ContinuousClock.Instant,
                             humanTimeout: Duration = ClaudePermissionIngress.humanTimeout,
                             onAccepted: () -> Void = {})
        -> ClaudePermissionIngress.Reply? {
        guard request.version == ClaudePermissionIngress.version else { return nil }
        #if canImport(Darwin)
        guard ContinuousClock.now < admissionDeadline,
              let expected = ClaudePermissionHostIdentity(encoded: expectedHostIdentity) else { return nil }
        return try? exchange(request, to: socketURL, expected: expected, final: .decision,
                             until: admissionDeadline, finalTimeout: humanTimeout,
                             onAccepted: onAccepted)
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

    private static let maximumReplyBytes = ClaudePermissionIngress.QuestionAnswers.maximumReplyBytes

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
                guard reply.requestID == request.requestID,
                      reply.version == request.version
                        || (reply.isQuestionAnswer
                            && reply.version == ClaudePermissionIngress.QuestionAnswers.replyVersion),
                      reply.isValid else {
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
                    guard final == .stop, reply.isValid, let continuation = reply.continuation,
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
