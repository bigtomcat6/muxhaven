import Foundation
import MuxHavenIngress
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct CodexNotifyConfigurationTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("notify-config-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    private func read(_ text: String) throws -> CodexNotifyConfiguration {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("config.toml")
        let data = Data(text.utf8)
        try data.write(to: file)
        let before = try FileManager.default.attributesOfItem(atPath: file.path)
        let result = CodexNotifyConfiguration.read(from: file)
        #expect(try Data(contentsOf: file) == data, "Parser must never change the config")
        let after = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(before[.modificationDate] as? Date == after[.modificationDate] as? Date)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["config.toml"])
        return result
    }

    @Test func readsTopLevelArrayWithRealTOMLEscapesCommentsAndMultilineArray() throws {
        let text = #"""
        model = "synthetic"
        # notify = ["not-a-command"]
        "noti\u0066y" = [
            'tool with spaces', # comment [ " ]
            "double\" quote", 'single\quote', "雪\U0001F98A",
            "line\n\t\b\f\r\\end", # trailing comma
        ] # ignored notify = []
        [projects."/throwaway/project"]
        trust_level = "trusted"
        notify = ["nested-only"]
        """#
        #expect(try read(text) == .arguments(["tool with spaces", "double\" quote", "single\\quote", "雪🦊", "line\n\t\u{8}\u{c}\r\\end"]))
        #expect(try read("notify = []\r\n") == .arguments([]))
        #expect(try read("'notify'=['cmd', ' spaced ', '\"quoted\"']") == .arguments(["cmd", " spaced ", "\"quoted\""]))
    }

    @Test func arrayTableKeysUseExactUTF8Identity() throws {
        let distinctKeys = #"""
        notify = ['kept']
        [["\u212a"]]
        x = 1
        [[K]]
        x = 2
        ["\u212a".details]
        flag = true
        [K.details]
        flag = false
        """#
        #expect(try read(distinctKeys) == .arguments(["kept"]))
        let hiddenConflict = #"""
        notify = ['kept']
        [["\u212a"]]
        x = 1
        [[K]]
        ["\u212a".x]
        y = 2
        """#
        #expect(try read(hiddenConflict) == .unreadable)
        let sameDecodedKey = #"""
        notify = ['kept']
        [[K]]
        [K.details]
        x = 1
        ["\u004b".details]
        y = 2
        """#
        #expect(try read(sameDecodedKey) == .unreadable)
    }

    @Test(arguments: [
        "", "# notify = ['comment']\n", "model='notify = [\\\"fake\\\"]'\n",
        "[profile]\nnotify=['nested']\n", "[profiles.work]\nnotify=['nested']\n",
        "[projects.'notify']\nnotify=['nested']\n", "notifying=['not-the-key']\n",
        "model='synthetic'\ncount=3\nflag=true\n[features]\nother=false\n"
    ])
    func absentOnlyForFullyUnderstoodConfig(_ text: String) throws {
        #expect(try read(text) == .absent)
    }

    @Test(arguments: ["", "notify=[]\n", "notify=['synthetic notify','space argument','雪']\n"])
    func arrayTablesPreserveOnlyTheTopLevelNotify(_ prefix: String) throws {
        let text = prefix + """
        [[synthetic]]
        flag = true
        notify = ['nested-only']
        [[synthetic]]
        flag = false
        notify = ['another-nested-command']
        """
        let expected: CodexNotifyConfiguration = prefix.isEmpty ? .absent
            : prefix == "notify=[]\n" ? .arguments([])
            : .arguments(["synthetic notify", "space argument", "雪"])
        #expect(try read(text) == expected)
    }

    @Test func nestedArrayTablesAndSubtablesBelongToTheirMostRecentParent() throws {
        let text = """
        notify = ['original-tool', '--original-option']
        [[workers]]
        name = 'first'
        [workers.details]
        flag = true
        [[workers.jobs]]
        name = 'one'
        [workers.jobs.details]
        notify = ['nested']
        [[workers.jobs]]
        name = 'two'
        [workers.jobs.details]
        notify = ['also-nested']
        [[workers]]
        name = 'second'
        [workers.details]
        flag = false
        [[workers.jobs]]
        name = 'three'
        [workers.jobs.details]
        notify = ['still-nested']
        """
        #expect(try read(text) == .arguments(["original-tool", "--original-option"]))
    }

    @Test func quotedArrayTableKeysRemainDistinctAndCannotImpersonateRootNotify() throws {
        let text = #"""
        notify = ['kept']
        [["literal.dot".'雪']]
        notify = ['nested-one']
        [["literal.dot".'雪']]
        notify = ['nested-two']
        [[literal.dot.雪]]
        """#
        // Bare Unicode is unsupported; quoting it yields a distinct valid table path.
        #expect(try read(text) == .unreadable)
        #expect(try read(text.replacingOccurrences(of: "[[literal.dot.雪]]", with: "[[literal.dot.'雪']]")) == .arguments(["kept"]))
        #expect(try read("[[synthetic.'notify']]\ncommand='nested'\n") == .absent)
    }

    @Test(arguments: [
        "[[synthetic]]\nflag=true\nflag=false",
        "[[synthetic]]\n[synthetic.details]\nx=1\n[synthetic.details]\ny=2",
        "[[synthetic]]\nchild=1\n[[synthetic.child]]",
        "[[synthetic]]\nchild=[]\n[[synthetic.child]]",
        "[[synthetic]]\n[synthetic.child]\n[[synthetic.child]]",
        "[[synthetic]]\n[[synthetic.child]]\n[synthetic.child]",
        "synthetic=[]\n[[synthetic]]", "synthetic=1\n[[synthetic]]",
        "[synthetic]\n[[synthetic]]", "[[synthetic]]\n[synthetic]",
        "[synthetic.child]\n[[synthetic]]", "[[synthetic.child]]\n[[synthetic]]",
        "[[notify]]\ncommand='not-a-string-array'",
        #"[["noti\u0066y"]]"#,
        "[[synthetic]\nflag=true", "[synthetic]]\nflag=true",
        "[[[synthetic]]]\nflag=true", "[[synthetic]] trailing",
        "[[synthetic]]\nx={a=1}", "[[synthetic]]\nx=1.5"
    ])
    func malformedOrConflictingArrayTablesNeverLoseAnEarlierNotify(_ suffix: String) throws {
        #expect(try read("notify=['must-not-be-replaced']\n" + suffix) == .unreadable)
    }

    @Test func arrayTableHeaderDepthKeepsTheExistingBound() throws {
        #expect(try read("[[" + Array(repeating: "part", count: 32).joined(separator: ".") + "]]\nx=1") == .absent)
        #expect(try read("[[" + Array(repeating: "part", count: 33).joined(separator: ".") + "]]\nx=1") == .unreadable)
    }

    @Test(arguments: [
        "notify='cmd'", "notify=42", "notify=true", "notify={ command='cmd' }",
        "notify=['cmd',1]", "notify=[['cmd']]", "notify=['']", "notify=['cmd','']",
        #"notify=["cmd", "\u0000"]"#, #"notify=["\uD800"]"#, #"notify=["\U00110000"]"#,
        #"notify=["bad\q"]"#, "notify=['unterminated]", "notify=['cmd'] trailing",
        "notify=['cmd' 'missing-comma']", "notify=[,]", "notify=['cmd',,]",
        "notify=['cmd']\nnotify=['other']", "notify=['cmd']\n'notify'=['same']",
        "notify=['cmd']\n\"noti\\u0066y\"=['other']",
        "notify.argv=['cmd']", "[notify]\nargv=['cmd']", "[[notify]]\nargv=['cmd']",
        "[profile]\nnotify=['nested']\n[profile]\nx=1", "x=1\nx=2",
        "x=1\n[x]\ny=2", "[x.y]\nz=1\n[x]\ny=2", "[x]\ny=1\n[x.y]\nz=2",
        "[broken\nnotify=['cmd']", "unknown syntax\nnotify=['cmd']",
        "[profile]\nnotify=['nested']\n[ ]", "notify=['cmd']\nx={a=1}",
        "notify=['cmd']\nx=1979-05-27", "notify=['cmd']\nx=01",
        "notify=['cmd']\nx=1 garbage", "notify=['cmd']\nx=\u{1}",
        "text=\"\"\"\nnotify=['fake']\n\"\"\"", "text='''\nnotify=['fake']\n'''",
        "notify=[\"\"\"multiline\"\"\"]", "notify=['''multiline''']",
        "text=\"\"\"unterminated\nnotify=['fake']", "notify=['cmd']\rmodel='bad newline'"
    ])
    func malformedAmbiguousOrUnsupportedIsUnreadableEvenAfterNotify(_ text: String) throws {
        #expect(try read(text) == .unreadable)
    }

    @Test func excessiveNestingFailsClosedRatherThanBuildingUnboundedTablePrefixes() throws {
        #expect(try read("[" + Array(repeating: "part", count: 33).joined(separator: ".") + "]\nx=1") == .unreadable)
        #expect(try read("x=" + String(repeating: "[", count: 17) + "1" + String(repeating: "]", count: 17)) == .unreadable)
    }

    @Test func filesystemReadsAreBoundedReadOnlyAndNoFollow() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let missing = dir.appendingPathComponent("missing.toml")
        #expect(CodexNotifyConfiguration.read(from: missing) == .absent)
        #expect(CodexNotifyConfiguration.read(from: dir) == .unreadable)
        #expect(CodexNotifyConfiguration.read(from: URL(string: "https://invalid/config.toml")!) == .unreadable)
        let file = dir.appendingPathComponent("config.toml")
        try Data([0xff, 0xfe]).write(to: file)
        #expect(CodexNotifyConfiguration.read(from: file) == .unreadable)
        try Data(repeating: 32, count: 1_048_577).write(to: file)
        #expect(CodexNotifyConfiguration.read(from: file) == .unreadable)
        try Data(("#" + String(repeating: "x", count: 1_048_575)).utf8).write(to: file)
        #expect(CodexNotifyConfiguration.read(from: file) == .absent)
        try Data("notify=['synthetic']".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)
        #expect(CodexNotifyConfiguration.read(from: file) == .unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(CodexNotifyConfiguration.read(from: link) == .unreadable)
        let parentLink = dir.appendingPathComponent("parent-link")
        try FileManager.default.createSymbolicLink(at: parentLink, withDestinationURL: dir)
        #expect(CodexNotifyConfiguration.read(from: parentLink.appendingPathComponent("config.toml")) == .unreadable)
        let dangling = dir.appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: missing)
        #expect(CodexNotifyConfiguration.read(from: dangling) == .unreadable)
        let hardlink = dir.appendingPathComponent("hardlink")
        try FileManager.default.linkItem(at: file, to: hardlink)
        #expect(CodexNotifyConfiguration.read(from: file) == .unreadable)
        try FileManager.default.removeItem(at: hardlink)
        let fifo = dir.appendingPathComponent("fifo")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        let start = ContinuousClock.now
        #expect(CodexNotifyConfiguration.read(from: fifo) == .unreadable)
        #expect(start.duration(to: .now) < .milliseconds(250))
        #expect(try Data(contentsOf: file) == Data("notify=['synthetic']".utf8))
    }
}
