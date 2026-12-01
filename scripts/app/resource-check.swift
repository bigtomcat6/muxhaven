import Foundation

/// Test entry point only: no app, Host, preferences store or provider startup.
@main
enum ResourceCheck {
    static func main() {
        let language = CommandLine.arguments[1]
        let expected: (String, String)
        switch language {
        case "en": expected = ("Home", "New shell")
        case "zh-Hans": expected = ("首页", "新建 Shell")
        default: fatalError("Unexpected test language")
        }
        precondition(Strings.home == expected.0, "Home localization: \(Strings.home)")
        precondition(Strings.newShell == expected.1, "New shell localization: \(Strings.newShell)")
        let launch = Strings.openCodeLaunchIssue(.olderHost)
        precondition(language == "zh-Hans" ? launch.contains("升级终端") && launch.contains("结束所有终端并更新") : launch.contains("Upgrade terminal") && launch.contains("Review End All Terminals and Update"))
        precondition(language == "zh-Hans" ? Strings.restoreV2Conversation.contains("恢复") : Strings.restoreV2Conversation.contains("OpenCode v2"))
        let missing = Strings.openCodeRecoveryIssue(.conversationMissing)
        let mismatch = Strings.openCodeRecoveryIssue(.directoryMismatch)
        let child = Strings.openCodeRecoveryIssue(.childConversation)
        let parent = Strings.openCodeRecoveryIssue(.parentMissing)
        if language == "zh-Hans" {
            precondition(missing == "当前存储位置不存在这个 OpenCode 对话，请检查对话 ID 和存储路径。")
            precondition(mismatch.contains("属于其他目录"))
            precondition(child.contains("子对话"))
            precondition(parent.contains("上级记录缺失") && parent.contains("无法确认"))
            precondition(Strings.restoreMainConversation == "恢复主对话？")
            precondition(Strings.recoveryRequiresHostUpdate == "运行中的后台 Host 版本较旧。 现有终端保持运行，新终端使用更新后的 Host。请逐个选择“升级终端…”；完成所有工作后，在“设置”中使用“查看“结束所有终端并更新”…”。")
        } else {
            precondition(missing.contains("does not exist"))
            precondition(mismatch.contains("different directory"))
            precondition(child.contains("child conversation"))
            precondition(parent.contains("ancestor") && parent.contains("cannot be verified"))
            precondition(Strings.restoreMainConversation == "Restore the main conversation?")
            precondition(Strings.recoveryRequiresHostUpdate.contains("Upgrade terminal") && Strings.recoveryRequiresHostUpdate.contains("Review End All Terminals and Update"))
        }
        print("PASS: owner Strings resolver, \(language), \(Strings.home), \(Strings.newShell)")
    }
}
