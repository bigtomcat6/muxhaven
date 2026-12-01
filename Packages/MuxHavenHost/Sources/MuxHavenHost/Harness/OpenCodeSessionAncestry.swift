import Foundation
import MuxHavenCore

/// One identity-only session row read from the owned service. It never carries
/// transcript content or a provider payload.
struct OpenCodeSessionRecord: Equatable, Sendable {
    let id: String
    let parentID: String?
    let directory: String
}

struct OpenCodeSessionAncestry: Equatable, Sendable {
    let root: HarnessSessionID
    let directory: String
}

enum OpenCodeSessionIdentifier {
    static func isValid(_ value: String) -> Bool {
        value.hasPrefix("ses") && value.utf8.count <= 256
            && value.utf8.allSatisfy { byte in
                (65...90).contains(byte) || (97...122).contains(byte)
                    || (48...57).contains(byte) || byte == 45 || byte == 95
            }
    }
}

/// Walks `OPENCODE_SESSION_ID` upward through identity-only metadata reads.
/// A root is accepted only when the complete chain is bounded, cycle-free, and
/// every row reports the same canonical directory. The caller still has to match
/// that root against the verified bound root and directory in its own service.
enum OpenCodeSessionAncestryResolver {
    static let maximumDepth = 64

    static func resolve(_ session: HarnessSessionID,
                        expectedDirectory: String?,
                        until deadline: ContinuousClock.Instant,
                        load: @Sendable (HarnessSessionID) async throws -> OpenCodeSessionRecord)
        async throws -> OpenCodeSessionAncestry {
        guard OpenCodeSessionIdentifier.isValid(session.rawValue) else {
            throw OpenCodeServiceError.invalidRequest
        }
        let expected = expectedDirectory.map(canonical)
        var current = session
        var seen: Set<String> = []
        var directory: String?
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw OpenCodeServiceError.startupTimedOut }
            guard seen.count < maximumDepth, seen.insert(current.rawValue).inserted else {
                throw OpenCodeServiceError.invalidRequest
            }
            let record = try await load(current)
            guard record.id == current.rawValue, OpenCodeSessionIdentifier.isValid(record.id),
                  validDirectory(record.directory) else {
                throw OpenCodeServiceError.invalidRequest
            }
            let canonicalDirectory = canonical(record.directory)
            if let directory, directory != canonicalDirectory {
                throw OpenCodeServiceError.invalidRequest
            }
            directory = canonicalDirectory
            if let expected, expected != canonicalDirectory {
                throw OpenCodeServiceError.invalidRequest
            }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw OpenCodeServiceError.startupTimedOut }
            if let parent = record.parentID {
                guard OpenCodeSessionIdentifier.isValid(parent), parent != record.id,
                      !seen.contains(parent) else {
                    throw OpenCodeServiceError.invalidRequest
                }
                current = HarnessSessionID(parent)
            } else {
                return OpenCodeSessionAncestry(root: current,
                                               directory: directory ?? record.directory)
            }
        }
    }

    private static func validDirectory(_ value: String) -> Bool {
        value.hasPrefix("/") && value.utf8.count <= 8_192 && !value.utf8.contains(0)
            && value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private static func canonical(_ value: String) -> String {
        URL(fileURLWithPath: value).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
