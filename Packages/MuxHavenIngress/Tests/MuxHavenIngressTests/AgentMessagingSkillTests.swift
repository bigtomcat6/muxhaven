import Foundation
import MuxHavenIngress
import Testing

struct AgentMessagingSkillTests {
    @Test func skillExplainsDiscoverySendingReplyingAndPeerTrust() {
        let skill = AgentMessagingSkill.markdown(hookExecutablePath: "/tmp/muxhaven-hook")
        #expect(skill.hasPrefix("---\nname: muxhaven-agents\n"))
        #expect(skill.contains("description:"))
        #expect(skill.contains("/tmp/muxhaven-hook agents list --json"))
        #expect(skill.contains("/tmp/muxhaven-hook agents send"))
        #expect(skill.lowercased().contains("reply"))
        #expect(skill.lowercased().contains("peer"))
        #expect(skill.lowercased().contains("not the user")
                    || skill.lowercased().contains("not from the user")
                    || skill.lowercased().contains("not a user"))
        #expect(skill.lowercased().contains("secret"))
        #expect(skill.lowercased().contains("large"))
        #expect(!skill.contains("~/.claude"))
        #expect(!skill.contains("claude-settings.json"))
        #expect(skill.utf8.count < 16_384)
    }

    @Test func skillQuotesAPathWithSpacesAndMetacharactersForTheShell() {
        let path = "/tmp/My Apps/it's $HOME; $(false) hook"
        let skill = AgentMessagingSkill.markdown(hookExecutablePath: path)
        let quoted = "'/tmp/My Apps/it'\\''s $HOME; $(false) hook'"
        #expect(skill.contains(quoted + " agents list --json"))
        #expect(skill.contains(quoted + " agents send"))
        #expect(!skill.contains(path + " agents list"))
    }

    @Test func skillKeepsMessageGuidanceShortAndBounded() {
        let skill = AgentMessagingSkill.markdown(hookExecutablePath: "/tmp/hook")
        #expect(skill.contains("short"))
        #expect(skill.contains("Do not retry"))
    }
}
