#if canImport(Darwin)
import Foundation
import MuxHavenCore

/// Explicit service-process injection after `OpenCodeServiceSnapshot` removes
/// every inherited `MUXHAVEN_*` value. It is never stored in the snapshot key or
/// persisted; a service generation owns exactly one socket/token pair.
struct OpenCodeAgentMessageBinding: Equatable, Sendable {
    let socketURL: URL
    let token: String
}

/// The validated token identifies one live owned service generation. The
/// endpoint itself stays in the registry and is never returned to the caller.
struct OpenCodeAgentMessageService: Equatable, Sendable {
    let generation: UUID
}

struct OpenCodeAgentMessageSender: Equatable, Sendable {
    let terminalID: TerminalSessionID
    let root: HarnessSessionID
    let directory: String
    let serviceGeneration: UUID
}

struct OpenCodeAgentMessageTarget: Equatable, Sendable {
    let ticket: OpenCodeServiceTicket
    let root: HarnessSessionID
    let directory: String
}

struct OpenCodeAgentMessagePrompt: Equatable, Sendable {
    let text: String
    let session: HarnessSessionID
    let directory: String
}

enum OpenCodeAgentMessageRoute {
    /// The provider's dedicated non-user peer-input route. It produces a
    /// non-user message role, so Host-stamped peer text cannot be mistaken for
    /// user input. The normal GUI Send path continues to use its unchanged prompt
    /// route and this is not a fallback for it.
    static let peer = "synthetic"
}

/// The Host-owned native-conversation admission decision. The Host must keep its
/// delivery gate closed from this check until the POST has started.
enum OpenCodeAgentMessageAdmission: Equatable, Sendable {
    case open
    case closed
}

/// A provider acknowledgement only. It is not delivery, a reply, or a completed
/// turn, and the caller must not retry an ambiguous submission automatically.
enum OpenCodeAgentMessageAcceptance: Equatable, Sendable {
    case accepted
}

/// The ambiguous peer-result class. It is thrown only after the request has
/// crossed the provider dispatch boundary; callers must not treat it as a
/// definite refusal or retry it automatically.
enum OpenCodeAgentMessageError: Error, Equatable, Sendable {
    case outcomeUnknown
}

enum OpenCodeAgentMessageToken {
    static func make() -> String {
        var generator = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: 32)
        for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func matches(_ provided: String, _ expected: String) -> Bool {
        let a = Array(provided.utf8), b = Array(expected.utf8)
        guard a.count == b.count, !a.isEmpty else { return false }
        var difference: UInt8 = 0
        for index in a.indices { difference |= a[index] ^ b[index] }
        return difference == 0
    }
}

enum OpenCodeAgentMessageSocket {
    /// Mirrors the `sockaddr_un.sun_path` bound used by the Host listener. A
    /// malformed path disables injection instead of breaking the terminal launch.
    static func isValid(_ url: URL) -> Bool {
        url.isFileURL && url.path.hasPrefix("/") && !url.path.isEmpty
            && !url.lastPathComponent.isEmpty && !url.path.utf8.contains(0)
            && url.path.utf8.count < 104 && url.path.utf8.count <= 8_192
    }
}
#endif
