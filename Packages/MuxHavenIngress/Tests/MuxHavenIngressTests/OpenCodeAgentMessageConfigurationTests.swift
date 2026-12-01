import Foundation
import Testing
@testable import MuxHavenIngress

struct OpenCodeAgentMessageConfigurationTests {
    @Test func addsTrialSkillPathWithoutReplacingInlineConfiguration() throws {
        let content = #"""
        {
          "$schema": "https://opencode.ai/config.json",
          "model": "fake/a",
          "theme": {"mode": "dark"},
          "skills": ["/Users/example/skills", "https://example.com/catalog/"]
        }
        """#
        var environment = [
            "OPENCODE_CONFIG": "/Users/example/opencode.jsonc",
            "OPENCODE_CONFIG_CONTENT": content,
        ]

        #expect(OpenCodeAgentMessageConfiguration.injectSkill(
            path: "/private/tmp/mh-skills/agent-messaging", into: &environment) == .injected)

        let object = try configuration(environment)
        #expect(object["$schema"] as? String == "https://opencode.ai/config.json")
        #expect(object["model"] as? String == "fake/a")
        #expect((object["theme"] as? [String: Any])?["mode"] as? String == "dark")
        #expect(object["skills"] as? [String] == [
            "/Users/example/skills",
            "https://example.com/catalog/",
            "/private/tmp/mh-skills/agent-messaging",
        ])
        #expect(environment["OPENCODE_CONFIG"] == "/Users/example/opencode.jsonc")
    }

    @Test func createsTheVerifiedSkillsArrayWhenAbsent() throws {
        var environment = ["OPENCODE_CONFIG": "/Users/example/opencode.jsonc"]

        #expect(OpenCodeAgentMessageConfiguration.injectSkill(
            path: "/private/tmp/mh-skills/agent-messaging", into: &environment) == .injected)

        let object = try configuration(environment)
        #expect(object["skills"] as? [String] == ["/private/tmp/mh-skills/agent-messaging"])
        #expect(environment["OPENCODE_CONFIG"] == "/Users/example/opencode.jsonc")
    }

    @Test func parsesJSONCCommentsAndTrailingCommas() throws {
        var environment = [
            "OPENCODE_CONFIG_CONTENT": #"""
            {
              // Keep this unrelated setting.
              "theme": "dark",
              "skills": ["/Users/example/one",],
            }
            """#,
        ]

        #expect(OpenCodeAgentMessageConfiguration.injectSkill(
            path: "/private/tmp/mh-skills/agent-messaging", into: &environment) == .injected)

        let object = try configuration(environment)
        #expect(object["theme"] as? String == "dark")
        #expect(object["skills"] as? [String] == [
            "/Users/example/one",
            "/private/tmp/mh-skills/agent-messaging",
        ])
    }

    @Test func deduplicatesTheExistingSkillPath() throws {
        var environment = [
            "OPENCODE_CONFIG_CONTENT": #"{"skills":["/private/tmp/mh-skills/agent-messaging"]}"#,
        ]
        let original = environment["OPENCODE_CONFIG_CONTENT"]

        #expect(OpenCodeAgentMessageConfiguration.injectSkill(
            path: "/private/tmp/mh-skills/agent-messaging", into: &environment) == .unchanged)
        #expect(environment["OPENCODE_CONFIG_CONTENT"] == original)
    }

    @Test func skipsUnsafeOrIncompatibleConfigurationWithoutMutation() throws {
        let original = #"{"skills":["/Users/example/one"],"theme":"dark"}"#
        for content in [
            "{",
            #"{"skills":"bad"}"#,
            #"{"skills":["ok", 1]}"#,
            #"{"skills":{"paths":["ok"]}}"#,
            #"{"skills":{"paths":["ok", 1]}}"#,
            String(repeating: " ", count: 65_537),
        ] {
            var environment = ["OPENCODE_CONFIG_CONTENT": content]
            #expect(OpenCodeAgentMessageConfiguration.injectSkill(
                path: "/private/tmp/mh-skills/agent-messaging", into: &environment) == .skipped)
            #expect(environment["OPENCODE_CONFIG_CONTENT"] == content)
        }

        for path in ["relative/skills", "/tmp/../escape", "/tmp/bad\u{0}path"] {
            var environment = ["OPENCODE_CONFIG_CONTENT": original]
            #expect(OpenCodeAgentMessageConfiguration.injectSkill(
                path: path, into: &environment) == .skipped)
            #expect(environment["OPENCODE_CONFIG_CONTENT"] == original)
        }
    }

    @Test func skillFileUsesTheSharedGenerator() throws {
        let directory = URL(fileURLWithPath: "/private/tmp/mh-skills/agent-messaging")
        let file = OpenCodeAgentMessageConfiguration.skillFile(
            in: directory, hookExecutablePath: "/Applications/MuxHaven/muxhaven-hook")
        #expect(file.url == directory.appendingPathComponent("SKILL.md"))
        #expect(String(decoding: file.contents, as: UTF8.self)
            == AgentMessagingSkill.markdown(hookExecutablePath: "/Applications/MuxHaven/muxhaven-hook"))
    }

    @Test func environmentKeysMatchTheSharedContract() {
        #expect(OpenCodeAgentMessageConfiguration.socketEnvironmentKey == "MUXHAVEN_AGENT_MESSAGE_SOCKET")
        #expect(OpenCodeAgentMessageConfiguration.tokenEnvironmentKey == "MUXHAVEN_AGENT_MESSAGE_TOKEN")
    }

    private func configuration(_ environment: [String: String]) throws -> [String: Any] {
        let content = try #require(environment["OPENCODE_CONFIG_CONTENT"])
        return try #require(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
    }
}
