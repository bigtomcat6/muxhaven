import Foundation
import MuxHavenCore

/// Host-owned OpenCode launch configuration for local peer messaging.
///
/// The verified OpenCode 2.x shape is a top-level `skills` array of directory or
/// URL strings. Inline `OPENCODE_CONFIG_CONTENT` contributes to the same merged
/// configuration as `OPENCODE_CONFIG`; this helper changes only the inline
/// document and never rewrites the selected file or any unrelated setting.
package enum OpenCodeAgentMessageConfiguration {
    package static let socketEnvironmentKey = MuxHavenEnvironment.agentMessagingSocket
    package static let tokenEnvironmentKey = MuxHavenEnvironment.agentMessagingToken

    package enum SkillInjection: Equatable, Sendable {
        /// The inline document was rewritten with the private skill source.
        case injected
        /// The source was already present; the document was not rewritten.
        case unchanged
        /// The existing document was not safe to merge; it was left byte-for-byte intact.
        case skipped
    }

    /// Adds one private skill directory to the launch-scoped inline configuration.
    ///
    /// A missing, malformed, oversized or incompatible `skills` value fails open
    /// by leaving the environment unchanged. Comments and formatting from the
    /// user's original JSONC are not retained because the result is normalized
    /// JSON; all parsed settings and skill sources are preserved. `OPENCODE_CONFIG`
    /// is never touched and still merges independently.
    @discardableResult
    package static func injectSkill(path: String, into environment: inout [String: String]) -> SkillInjection {
        guard validSkillPath(path) else { return .skipped }
        guard let merge = try? inlineConfiguration(
            adding: path, to: environment["OPENCODE_CONFIG_CONTENT"]) else {
            return .skipped
        }
        switch merge {
        case .updated(let content):
            environment["OPENCODE_CONFIG_CONTENT"] = content
            return .injected
        case .unchanged:
            return .unchanged
        }
    }

    /// The shared launch-scoped skill content. The caller owns creation of the
    /// private dedicated source directory and writes this as its `SKILL.md`.
    package static func skillFile(in directory: URL, hookExecutablePath: String) -> GeneratedFile {
        GeneratedFile(url: directory.appendingPathComponent("SKILL.md"),
                      contents: Data(AgentMessagingSkill.markdown(hookExecutablePath: hookExecutablePath).utf8))
    }

    private enum Merge {
        case updated(String)
        case unchanged
    }

    private static func inlineConfiguration(adding path: String, to content: String?) throws -> Merge {
        var object: [String: Any]
        if let content, !content.isEmpty {
            guard content.utf8.count <= 65_536,
                  let data = try? OpenCodeBridgeLaunch.jsonData(Data(content.utf8)),
                  let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Failure.invalidConfiguration
            }
            object = parsed
        } else {
            object = [:]
        }

        let skills: [String]
        if let existing = object["skills"] {
            guard let values = existing as? [Any],
                  values.allSatisfy({ $0 is String }) else {
                throw Failure.invalidConfiguration
            }
            skills = values.compactMap { $0 as? String }
        } else {
            skills = []
        }
        guard !skills.contains(path) else { return .unchanged }
        object["skills"] = skills + [path]
        return .updated(try encode(object))
    }

    private static func encode(_ object: [String: Any]) throws -> String {
        guard JSONSerialization.isValidJSONObject(object) else { throw Failure.invalidConfiguration }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        guard data.count <= 65_536 else { throw Failure.invalidConfiguration }
        return String(decoding: data, as: UTF8.self)
    }

    private static func validSkillPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.isEmpty, path.utf8.count <= 8_192, !path.utf8.contains(0),
              !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
              !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == "." || $0 == ".." }) else {
            return false
        }
        return true
    }

    private enum Failure: Error { case invalidConfiguration }
}
