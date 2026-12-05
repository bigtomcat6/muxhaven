#if os(macOS)
import Foundation
import Testing
@testable import MuxHavenMac

/// Guards the Simplified Chinese table against missing keys and mixed terminology
/// (UI icon spec §11): 会话 is a MuxHaven session, 对话 a harness conversation.
struct LocalizationTests {
    @Test func managedConversationReviewKeysResolveInBothLocales() throws {
        let keys = [
            "Native OpenCode conversation tabs", "Surface lifecycle", "Saved conversation tabs",
            "The native conversation client will stop. Its saved tabs and selection are reviewed for restoration; in-flight work and unsent text are not transferred.",
            "This Host does not support verified native conversation lifecycle. Existing sessions are unchanged.",
            "The target Host does not support verified native conversation restoration. The source is unchanged.",
            "Open a new native conversation (no conversation history)",
            "Leave the conversation ID empty to restore compatible saved tabs and selection. Enter an ID to choose an explicit conversation instead.",
            "The saved native conversation is restored by its Host; no TUI resume command is used.",
            "End stops the native conversation client and its owned work; it does not delete provider history."
        ]
        for locale in ["en", "zh-Hans"] {
            let table = try #require(NSDictionary(contentsOf: Self.appDirectory.appending(
                path: "Resources/\(locale).lproj/Localizable.strings")) as? [String: String])
            for key in keys { #expect(table[key]?.isEmpty == false, "Missing \(locale): \(key)") }
        }
    }

    private static let appDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Apps/MuxHavenMac")

    private func chinese() throws -> [String: String] {
        let url = Self.appDirectory.appending(path: "Resources/zh-Hans.lproj/Localizable.strings")
        return try #require(NSDictionary(contentsOf: url) as? [String: String])
    }

    @Test func everyLiteralStringsKeyHasASimplifiedChineseEntry() throws {
        let source = try String(contentsOf: Self.appDirectory.appending(path: "Strings.swift"), encoding: .utf8)
        let pattern = try NSRegularExpression(pattern: #"String\(localized: "((?:[^"\\]|\\.)*)""#)
        let keys = pattern.matches(in: source, range: NSRange(source.startIndex..., in: source)).compactMap { match -> String? in
            guard let range = Range(match.range(at: 1), in: source) else { return nil }
            let key = String(source[range])
            if key.contains(#"\("#) { return nil }
            return key.replacingOccurrences(of: #"\""#, with: "\"").replacingOccurrences(of: #"\\"#, with: "\\")
        }
        #expect(keys.count > 100)
        let table = try chinese()
        for key in keys {
            #expect(table[key] != nil, "missing zh-Hans: \(key)")
        }
    }

    @Test func quickSwitchKeysResolveInBothLocales() throws {
        let keys = ["Quick switch", "Search loaded sessions and actions", "All", "Needs you",
                    "No matching sessions or actions", "Results changed. Choose a current result.",
                    "Searches loaded sessions. Load earlier sessions to search more history.",
                    "Use ↑/↓ to choose, Return to open, Escape to cancel."]
        for locale in ["en", "zh-Hans"] {
            let url = Self.appDirectory.appending(path: "Resources/\(locale).lproj/Localizable.strings")
            let table = try #require(NSDictionary(contentsOf: url) as? [String: String])
            for key in keys { #expect(table[key]?.isEmpty == false, "Missing \(locale): \(key)") }
        }
    }

    @Test func disconnectedTerminalScreenHasADistinctLocalizedStatus() throws {
        for locale in ["en", "zh-Hans"] {
            let url = Self.appDirectory.appending(path: "Resources/\(locale).lproj/Localizable.strings")
            let table = try #require(NSDictionary(contentsOf: url) as? [String: String])
            let disconnected = try #require(table["Terminal screen disconnected."])
            #expect(!disconnected.isEmpty)
            #expect(disconnected != table["The terminal screen could not be connected."])
        }
    }

    @Test func conversationSurfaceKeysResolveInBothLocales() throws {
        let key = "Native conversation"
        let tui = "Terminal TUI"
        let switchSurface = "Switch OpenCode surface"
        let switchingToTUI = "Opening the OpenCode TUI. Unsent text in the conversation stays behind."
        let switchingToGUI = "Opening the native conversation. Unsent TUI text stays behind."
        let draftAttachments = "Text draft only; pasted files and images stay in the conversation."
        let fallback = "This OpenCode version does not support the native conversation; opened the TUI instead."
        let empty = "No conversation entries yet."
        let newTab = "New OpenCode tabs"
        let outcome = "Switch outcome not confirmed"
        let exactChinese = [
            key: "原生对话", tui: "终端 TUI", switchSurface: "切换 OpenCode 界面",
            switchingToTUI: "正在打开 OpenCode TUI。对话中未发送的文字会留在原处。",
            switchingToGUI: "正在打开原生对话。TUI 中未发送的文字会留在原处。",
            draftAttachments: "仅传递文字草稿；粘贴的文件和图片会留在对话中。",
            fallback: "此 OpenCode 版本不支持原生对话，已改为打开 TUI。",
            empty: "对话暂无内容。",
            newTab: "新建 OpenCode 标签页",
            outcome: "切换结果未确认",
        ]
        for locale in ["en", "zh-Hans"] {
            let url = Self.appDirectory.appending(path: "Resources/\(locale).lproj/Localizable.strings")
            let table = try #require(NSDictionary(contentsOf: url) as? [String: String])
            for value in exactChinese.keys { #expect(table[value]?.isEmpty == false, "Missing \(locale): \(value)") }
        }
        let table = try chinese()
        for (key, value) in exactChinese { #expect(table[key] == value, "\(key)") }
    }

    @Test func terminalWordOnlyWhereTheKeySaysTerminal() throws {
        for (key, value) in try chinese() where value.contains("终端") {
            #expect(key.contains("erminal"), "终端 used for: \(key)")
        }
    }

    @Test func sessionAndConversationTermsMatchSpec() throws {
        let table = try chinese()
        let exact = [
            "OpenCode shared service is unavailable; retry or update the background Host": "OpenCode 共享服务不可用，请重试或更新后台 Host",
            "Starting the shared OpenCode service timed out; retry without ending other sessions": "OpenCode 共享服务启动超时，请重试，无需结束其他会话",
            "Some OpenCode work could not be safely ended; other sessions were preserved": "部分 OpenCode 任务无法安全结束，其他会话已保留",
            "Restore session…": "恢复会话…",
            "Restore interrupted sessions?": "恢复中断的会话？",
            "Saved sessions are ready to review. Confirm each conversation and its configuration before restoring. You can also restore later from its session page.":
                "会话记录已保留。恢复前请逐个确认对话和配置，也可以稍后从会话页面恢复。",
            "Review sessions": "查看待恢复会话",
            "Load earlier sessions": "加载更早的会话",
            "Could not save session details. Please retry.": "无法保存会话信息，请重试。",
            "This terminal has ended. Its record is retained; its old screen may no longer be available.":
                "此会话已结束，记录已保留，旧屏幕内容可能已不可用。",
            "Applies to new sessions. Running sessions keep their current setting.": "对新会话生效；运行中的会话保持原设置。",
            "Last confirmed conversation": "最后确认的对话",
            "Restore the last confirmed OpenCode conversation": "恢复最后确认的 OpenCode 对话",
            "Open a new OpenCode TUI (no conversation history)": "开启新的 OpenCode 对话（不恢复历史）",
            "Recovery failed. Check the saved conversation, directory and configuration, then retry.":
                "恢复失败。请检查原对话、目录和配置后重试。",
        ]
        for (key, value) in exact {
            #expect(table[key] == value, "\(key)")
        }
        let suffixes = [
            "Keep tasks running in the background, or end them now. All session records will be retained.": "所有会话记录都会保留。",
            "Some tasks could not be ended. MuxHaven remains open; session records are retained.": "会话记录已保留。",
        ]
        for (key, suffix) in suffixes {
            #expect(table[key]?.hasSuffix(suffix) == true, "\(key)")
        }
        let prefixes = [
            "Confirm the Session ID. Switching history without sending a prompt may not update this record. Restore uses opencode -s with the configuration below.": "请确认对话 ID",
            "Enter a valid OpenCode Session ID and absolute directory and storage paths.": "请输入有效的 OpenCode 对话 ID",
        ]
        for (key, prefix) in prefixes {
            #expect(table[key]?.hasPrefix(prefix) == true, "\(key)")
        }
    }

    @Test func lanSharingStatusKeysResolveInBothLocales() throws {
        let keys = [
            "LAN sharing", "Sharing status", "Interface",
            "Status only. This build has no verified Developer ID enrollment, starts no LAN listener, leaves sharing controls inactive and keeps remote input disabled.",
            "Off", "Unavailable",
            "LAN sharing status is unavailable for the current Host connection. Nothing was started or changed.",
            "Read-only status of the running Host's LAN sharing. Refreshing never starts a Host, opens a listener or changes a setting.",
            "Refresh LAN sharing status"
        ]
        for locale in ["en", "zh-Hans"] {
            let table = try #require(NSDictionary(contentsOf: Self.appDirectory.appending(
                path: "Resources/\(locale).lproj/Localizable.strings")) as? [String: String])
            for key in keys { #expect(table[key]?.isEmpty == false, "Missing \(locale): \(key)") }
        }
    }

    @Test func repositoryReviewStatesResolveInBothLocales() throws {
        let keys = ["Changes", "Staged", "Unstaged", "Untracked", "Conflicted", "Refresh changes", "No local changes", "Select a file to review its changes.", "Binary file. Open it in an editor to inspect it.", "Preview truncated. Open the file in an editor to see more.", "Untracked file. Open or reveal it to inspect its contents.", "This folder is not a Git worktree.", "This Host does not support Git review.", "The repository changed. Refresh to review its current state.", "The selected editor is no longer installed. Choose another app in Settings.", "Could not save the editor choice. Please retry.", "%lld changed · %lld staged · %lld unstaged · %lld untracked · %lld conflicted"]
        for locale in ["en", "zh-Hans"] {
            let table = try #require(NSDictionary(contentsOf: Self.appDirectory.appending(path: "Resources/\(locale).lproj/Localizable.strings")) as? [String: String])
            for key in keys { #expect(table[key]?.isEmpty == false, "Missing \(locale): \(key)") }
        }
    }

    /// Outdated-Host problems and the one operations-guidance sentence are split:
    /// Settings names per-terminal `Upgrade terminal…` and the reviewed destructive
    /// all-terminal update exactly once. Old Host wire reasons keep their raw English
    /// keys for compatibility, but their localized values describe only the problem.
    /// The confirmed-dead resolver/button/abstract-guidance keys are gone.
    @Test func outdatedHostGuidanceNamesReachableActions() throws {
        let appDirectory = Self.appDirectory
        let source = try String(contentsOf: appDirectory.appending(path: "Strings.swift"),
                                encoding: .utf8)
        #expect(!source.contains("static var updateBackgroundHost"),
                "the unreferenced Update Background Host resolver is still declared")
        #expect(!source.contains("static var endAllAndUpdate"),
                "the unreferenced End All Terminals and Update resolver is still declared")
        #expect(!source.contains("Upgrade terminal or end all terminals to update guidance"),
                "the abstract guidance key is still declared")

        let english = try #require(NSDictionary(contentsOf: appDirectory.appending(
            path: "Resources/en.lproj/Localizable.strings")) as? [String: String])
        let chinese = try #require(NSDictionary(contentsOf: appDirectory.appending(
            path: "Resources/zh-Hans.lproj/Localizable.strings")) as? [String: String])
        #expect(english["Update Background Host…"] == nil)
        #expect(english["End All Terminals and Update"] == nil)
        #expect(chinese["Update Background Host…"] == nil)
        #expect(chinese["End All Terminals and Update"] == nil)

        for retiredGuideKey in [
            "Upgrade terminal or end all terminals to update guidance",
            "To move a terminal to the updated Host, choose Upgrade terminal…; after finishing all work, use Review End All Terminals and Update… in Settings.",
        ] {
            #expect(english[retiredGuideKey] == nil, "retired guidance remains in en: \(retiredGuideKey)")
            #expect(chinese[retiredGuideKey] == nil, "retired guidance remains in zh-Hans: \(retiredGuideKey)")
        }

        let guideKey = "Existing terminals keep running; new terminals use the updated Host. Per terminal, choose Upgrade terminal…; after finishing all work, use Review End All Terminals and Update… in Settings."
        let enGuide = try #require(english[guideKey], "missing en guidance: \(guideKey)")
        let zhGuide = try #require(chinese[guideKey], "missing zh-Hans guidance: \(guideKey)")
        #expect(enGuide == guideKey, "the English guidance value must be its literal sentence: \(enGuide)")
        #expect(guideKey.contains("terminal"),
                "the guidance key is not a true English sentence containing terminal: \(guideKey)")
        #expect(enGuide.contains("Existing terminals keep running"),
                "en guidance does not state that existing terminals keep running: \(enGuide)")
        #expect(enGuide.contains("new terminals use the updated Host"),
                "en guidance does not state the effect on new terminals: \(enGuide)")
        #expect(enGuide.contains("Upgrade terminal…"),
                "en guidance lost the per-terminal action: \(enGuide)")
        #expect(enGuide.contains("Review End All Terminals and Update…"),
                "en guidance lost the reviewed all-terminal action: \(enGuide)")
        #expect(zhGuide.contains("现有终端保持运行"),
                "zh guidance does not state that existing terminals keep running: \(zhGuide)")
        #expect(zhGuide.contains("新终端使用更新后的 Host"),
                "zh guidance does not state the effect on new terminals: \(zhGuide)")
        #expect(zhGuide.contains("升级终端…"),
                "zh guidance lost the per-terminal action: \(zhGuide)")
        #expect(zhGuide.contains("结束所有终端并更新"),
                "zh guidance lost the reviewed all-terminal action: \(zhGuide)")
        #expect(zhGuide.contains("在“设置”中"),
                "zh guidance does not place the reviewed action in Settings: \(zhGuide)")

        let appProblems = [
            "This Host does not support worktree launch.",
            "This Host does not support Git review.",
            "The running Host does not support the latest monitoring details.",
        ]
        for key in appProblems {
            let en = try #require(english[key], "missing en problem: \(key)")
            let zh = try #require(chinese[key], "missing zh-Hans problem: \(key)")
            #expect(en == key, "en problem key must resolve to its literal sentence: \(en)")
            #expect(!en.contains("Upgrade terminal") && !en.contains("Review End All Terminals and Update"),
                    "en problem duplicates the operations guidance: \(en)")
            #expect(!zh.contains("终端"),
                    "zh problem describes operations, not its problem: \(zh)")
            #expect(!zh.contains("升级终端") && !zh.contains("结束所有终端并更新"),
                    "zh problem duplicates the operations guidance: \(zh)")
        }

        let retiredAppKeys = [
            "This Host does not support worktree launch. Finish current work and choose Update Background Host in Settings.",
            "This Host does not support Git review. Update Background Host in Settings after finishing current work.",
            "The running Host does not support the latest monitoring details. Existing terminals keep running; choose Update Background Host in Settings after finishing your tasks.",
        ]
        for key in retiredAppKeys {
            #expect(english[key] == nil, "retired app key remains in en: \(key)")
            #expect(chinese[key] == nil, "retired app key remains in zh-Hans: \(key)")
        }

        // Old Host wire reasons are raw English compatibility keys. They stay, but
        // their values describe only the problem, never per-terminal guidance.
        let legacyWireKeys = [
            "An older background Host is still running. Existing terminals are preserved. After finishing your tasks, choose Update Background Host in Settings before starting or restoring a harness.",
            "The running Host cannot launch version-aware OpenCode; finish your tasks and choose Update Background Host in Settings",
        ]
        for key in legacyWireKeys {
            let en = try #require(english[key], "legacy wire key missing from en: \(key)")
            let zh = try #require(chinese[key], "legacy wire key missing from zh-Hans: \(key)")
            #expect(!en.contains("Upgrade terminal") && !en.contains("Review End All Terminals and Update"),
                    "legacy en value duplicates the operations guidance: \(en)")
            #expect(!en.contains("Update Background Host"),
                    "legacy en value still points at the removed update button: \(en)")
            #expect(!zh.contains("升级终端") && !zh.contains("结束所有终端并更新"),
                    "legacy zh value duplicates the operations guidance: \(zh)")
            #expect(!zh.contains("更新后台 Host"),
                    "legacy zh value still points at the removed update button: \(zh)")
        }
        let openCodeLegacyKey = legacyWireKeys[1]
        #expect(openCodeLegacyKey == "The running Host cannot launch version-aware OpenCode; finish your tasks and choose Update Background Host in Settings",
                "the raw OpenCode olderHost wire key changed")
        #expect(!openCodeLegacyKey.contains("terminal"),
                "the OpenCode legacy wire key unexpectedly names a terminal")
        let openCodeLegacyChinese = try #require(chinese[openCodeLegacyKey])
        #expect(!openCodeLegacyChinese.contains("终端"),
                "the OpenCode legacy Chinese problem invents a terminal term")

        let messageBases: [(String, String)] = [
            (Strings.worktreeUnsupported, appProblems[0]),
            (Strings.repositoryUnsupported, appProblems[1]),
            (try #require(Strings.hostStatusDetailLimitation(statusRevision: 3)), appProblems[2]),
            (Strings.recoveryRequiresHostUpdate, legacyWireKeys[0]),
            (Strings.openCodeLaunchIssue(.olderHost), legacyWireKeys[1]),
        ]
        for (message, baseKey) in messageBases {
            let en = try #require(english[baseKey])
            let zh = try #require(chinese[baseKey])
            #expect([en + " " + enGuide, zh + " " + zhGuide].contains(message),
                    "resolved message does not compose the localized problem and the one guidance sentence: \(message)")
        }
    }

}
#endif
