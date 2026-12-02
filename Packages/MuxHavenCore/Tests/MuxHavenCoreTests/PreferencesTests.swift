import Foundation
import Testing
@testable import MuxHavenCore
#if canImport(Darwin)
import Darwin
#endif

@Suite("Preferences")
struct PreferencesTests {

    @Test func preventIdleSleepDefaultsOnAndRoundTrips() throws {
        let legacy = try JSONDecoder().decode(Preferences.self, from: Data("{}".utf8))
        #expect(legacy.preventIdleSleep)
        var value = legacy
        value.preventIdleSleep = false
        let decoded = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(value))
        #expect(!decoded.preventIdleSleep)
    }

    @Test func hostPermissionPreferenceDefaultsOffAndRejectsMalformedOrUnsafeFiles() throws {
        let root = try fixture(); defer { try? fm.removeItem(at: root) }
        let store = PreferencesStore(directory: root)
        let hostFile = root.appendingPathComponent("agent-messaging-peer-answers")
        let appFile = root.appendingPathComponent("preferences.json")
        try write(Data(#"{"agentMessagingPeerAnswers":true}"#.utf8), to: appFile)
        #expect(!store.loadAgentMessagingPeerAnswers(), "Do not migrate or fall back to the draft JSON key")
        try store.save(store.load())
        #expect(!fm.fileExists(atPath: hostFile.path))

        for malformed in ["", "true", "true \n", "TRUE\n", "true\nfalse\n"] {
            try write(Data(malformed.utf8), to: hostFile)
            #expect(!store.loadAgentMessagingPeerAnswers())
        }
        try write(Data("true\n".utf8), to: hostFile)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: hostFile.path)
        #expect(!store.loadAgentMessagingPeerAnswers())
        try fm.removeItem(at: hostFile)
        let redirected = root.appendingPathComponent("redirected")
        try write(Data("true\n".utf8), to: redirected)
        try fm.createSymbolicLink(at: hostFile, withDestinationURL: redirected)
        #expect(!store.loadAgentMessagingPeerAnswers())
    }

    @Test func stagedAppSaveCannotEraseOrResurrectHostPermissionPreference() throws {
        let root = try fixture(); defer { try? fm.removeItem(at: root) }
        let appFile = root.appendingPathComponent("preferences.json")
        let hostFile = root.appendingPathComponent("agent-messaging-peer-answers")
        let store = PreferencesStore(directory: root)
        try store.save(Preferences())
        var stale = store.load()
        stale.shellIntegration = false

        for enabled in [true, false] {
            // Model an older app's last rename after all of its file checks.
            // The staged document has the obsolete key with the inverse value.
            let appBytes = Data("{\"agentMessagingPeerAnswers\":\(!enabled)}".utf8)
            let staged = root.appendingPathComponent(".staged-preferences")
            try write(appBytes, to: staged)
            let hostBytes = Data("\(enabled)\n".utf8)
            try write(hostBytes, to: hostFile)
            try #require(rename(staged.path, appFile.path) == 0)
            #expect(store.loadAgentMessagingPeerAnswers() == enabled)

            // A current app save also cannot write the dedicated file.
            try store.save(stale)
            #expect(store.loadAgentMessagingPeerAnswers() == enabled)
            #expect(!store.load().shellIntegration)
            #expect(try Data(contentsOf: hostFile) == hostBytes)
        }
    }

    @Test func loadResultDistinguishesMissingFromFailedReads() throws {
        let root = try fixture(); defer { try? fm.removeItem(at: root) }
        let store = PreferencesStore(directory: root)
        #expect(store.loadResult() == .missing)
        let absentDirectory = root.appendingPathComponent("absent")
        #expect(PreferencesStore(directory: absentDirectory).loadResult() == .missing)
        #expect(!fm.fileExists(atPath: absentDirectory.path))

        var value = Preferences()
        value.preventIdleSleep = false
        try store.save(value)
        #expect(store.loadResult() == .loaded(value))

        let file = root.appendingPathComponent("preferences.json")
        let invalid = Data("not-json".utf8)
        try write(invalid, to: file)
        #expect(store.loadResult() == .failed)
        #expect(store.loadResult() == .failed, "polling must not turn a failed read into an absent file")
        #expect(fm.fileExists(atPath: file.path))
        // Legacy callers still quarantine the invalid file and get defaults.
        #expect(store.load() == Preferences())
        #expect(try Data(contentsOf: root.appendingPathComponent("preferences.json.corrupt")) == invalid)
    }

    @Test func externalEditorMigratesAndRoundTrips() throws {
        var value = try JSONDecoder().decode(Preferences.self, from: Data("{}".utf8))
        #expect(value.externalEditorBundleIdentifier == nil)
        value.externalEditorBundleIdentifier = "org.example.Editor"
        #expect(try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(value)).externalEditorBundleIdentifier == "org.example.Editor")
    }
    @Test func corruptEditorIdentifierFollowsExistingQuarantinePolicy() throws {
        let root = try fixture(); defer { try? fm.removeItem(at: root) }
        try write(Data(#"{"externalEditorBundleIdentifier":17}"#.utf8), to: root.appendingPathComponent("preferences.json"))
        #expect(PreferencesStore(directory: root).load().externalEditorBundleIdentifier == nil)
        #expect(fm.fileExists(atPath: root.appendingPathComponent("preferences.json.corrupt").path))
    }

    private let fm = FileManager.default

    private func fixture() throws -> URL {
        let root = fm.temporaryDirectory.appendingPathComponent("preferences-tests-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }

    private func populated() -> Preferences {
        var value = Preferences()
        let id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        value.workspaces = [Workspace(id: id, name: "Synthetic workspace 雪", claimedRepositories: ["/synthetic/repo/.git"])]
        value.collapsedGroups = [.workspace(id), .repository(commonDirectory: "/synthetic/repo/.git")]
        value.mutedGroups = [.directory(path: "/synthetic/a b'ç")]
        value.recentDirectories = ["/synthetic/new", "/synthetic/old"]
        value.lastLaunch = HarnessStartup(harness: .codexCLI)
        value.lastLaunchDirectory = "/synthetic/a b'ç"
        value.shellIntegration = false
        value.openCodeNativeTabs = false
        value.openCodeNewTabSurface = .tui
        value.appearance = .nightSlate
        value.hiddenRetiredHostIDs = [UUID(uuidString: "77777777-8888-9999-aaaa-bbbbbbbbbbbb")!]
        return value
    }

    private func write(_ data: Data, to url: URL, mode: Int = 0o600) throws {
        try data.write(to: url)
        try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    @Test func recentSessionRecordsMigrateNormalizeAndRoundTrip() throws {
        let old = try JSONDecoder().decode(Preferences.self, from: Data(#"{"shellIntegration":false}"#.utf8))
        #expect(old.recentSessionRecords.isEmpty)
        let ids = (1...25).map { UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", $0))! }
        var value = old
        value.recentSessionRecords = [ids[0], ids[0]] + ids
        #expect(value.recentSessionRecords == Array(ids.prefix(20)))
        let decoded = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(value))
        #expect(decoded.recentSessionRecords == Array(ids.prefix(20)))
        #expect(!decoded.shellIntegration)
    }

    @Test func corruptRecentSessionRecordsFollowExistingQuarantinePolicy() throws {
        let root = try fixture(); defer { try? fm.removeItem(at: root) }
        let bytes = Data(#"{"recentSessionRecords":["not-a-uuid"]}"#.utf8)
        try write(bytes, to: root.appendingPathComponent("preferences.json"))
        let value = PreferencesStore(directory: root).load()
        #expect(value.recentSessionRecords.isEmpty)
        #expect(fm.fileExists(atPath: root.appendingPathComponent("preferences.json.corrupt").path))
    }

    @Test func hiddenRetiredHostIDsMigrateDeduplicateAndRoundTrip() throws {
        let legacy = try JSONDecoder().decode(Preferences.self, from: Data(#"{"shellIntegration":false}"#.utf8))
        #expect(legacy.hiddenRetiredHostIDs.isEmpty)
        let a = UUID(), b = UUID()
        var value = populated()
        value.hiddenRetiredHostIDs = [b, a, b]
        #expect(value.hiddenRetiredHostIDs == [b, a])
        let decoded = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(value))
        #expect(decoded.hiddenRetiredHostIDs == [b, a])
        #expect(decoded.workspaces == value.workspaces)
        #expect(!decoded.shellIntegration)
    }

    @Test func abandonedRecordLevelHiddenKeyIsNotMistakenForAHostIdentity() throws {
        let bytes = Data(#"""
        {"hiddenRetiredSessionRecords":["77777777-8888-9999-aaaa-bbbbbbbbbbbb"]}
        """#.utf8)
        #expect(try JSONDecoder().decode(Preferences.self, from: bytes).hiddenRetiredHostIDs.isEmpty)
    }

    @Test func corruptHiddenRetiredHostIDsFollowExistingQuarantinePolicy() throws {
        let root = try fixture(); defer { try? fm.removeItem(at: root) }
        let bytes = Data(#"{"hiddenRetiredHostIDs":["not-a-uuid"]}"#.utf8)
        try write(bytes, to: root.appendingPathComponent("preferences.json"))
        let value = PreferencesStore(directory: root).load()
        #expect(value.hiddenRetiredHostIDs.isEmpty)
        #expect(fm.fileExists(atPath: root.appendingPathComponent("preferences.json.corrupt").path))
    }

    @Test func hiddenRetiredHostIDsStayBoundedByHostBuildsNotRecords() throws {
        let root = try fixture(); defer { try? fm.removeItem(at: root) }
        // A realistic Host directory retains far fewer builds than this; one
        // identity per retired build keeps the fixed-size file independent of
        // how many sessions the build ever ran.
        var value = Preferences()
        value.hiddenRetiredHostIDs = Set((0..<256).map { _ in UUID() })
        let store = PreferencesStore(directory: root)
        try store.save(value)
        #expect(store.load().hiddenRetiredHostIDs == value.hiddenRetiredHostIDs)
    }

    @Test func roundTrip() throws {
        let root = try fixture()
        defer { try? fm.removeItem(at: root) }
        let store = PreferencesStore(directory: root.appendingPathComponent("a b'ç"))
        let expected = populated()
        try store.save(expected)
        #expect(store.load() == expected)
    }

    @Test func workspaceDirectoryMigratesAndRoundTrips() throws {
        let root = try fixture()
        defer { try? fm.removeItem(at: root) }
        let legacy = Data(#"""
        {"workspaces":[{"id":"11111111-2222-3333-4444-555555555555","name":"Legacy","claimedRepositories":[]}]}
        """#.utf8)
        #expect(try JSONDecoder().decode(Preferences.self, from: legacy).workspaces.first?.directory == nil)
        let store = PreferencesStore(directory: root)
        var value = populated()
        value.workspaces[0].directory = "/synthetic/projects"
        try store.save(value)
        #expect(store.load() == value)
        #expect(store.load().workspaces.first?.directory == "/synthetic/projects")
        value.workspaces[0].directory = nil
        try store.save(value)
        #expect(store.load() == value)
        #expect(store.load().workspaces.first?.directory == nil)
    }

    @Test func openCodeNativeTabTakeoverDefaultsOnAndRoundTrips() throws {
        let legacy = try JSONDecoder().decode(Preferences.self, from: Data(#"{"shellIntegration":false}"#.utf8))
        #expect(legacy.openCodeNativeTabs)
        var value = populated()
        value.openCodeNativeTabs = true
        let decoded = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(value))
        #expect(decoded.openCodeNativeTabs)
        #expect(!decoded.shellIntegration)
    }

    @Test func openCodeNewTabSurfaceDefaultsToConversationAndRoundTrips() throws {
        let legacy = try JSONDecoder().decode(Preferences.self, from: Data(#"{"shellIntegration":false}"#.utf8))
        #expect(legacy.openCodeNewTabSurface == .conversation)
        var value = populated()
        value.openCodeNewTabSurface = .tui
        let decoded = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(value))
        #expect(decoded.openCodeNewTabSurface == .tui)
        #expect(!decoded.shellIntegration)
        // A surface from a newer build must not make the rest of the file unreadable.
        let newer = try JSONDecoder().decode(Preferences.self, from: Data(#"{"openCodeNewTabSurface":"browser","shellIntegration":false}"#.utf8))
        #expect(newer.openCodeNewTabSurface == .conversation)
        #expect(!newer.shellIntegration)
    }

    @Test func appearanceDefaultsAndToleratesUnknownThemes() throws {
        let legacy = try JSONDecoder().decode(Preferences.self, from: Data(#"{"shellIntegration":false}"#.utf8))
        #expect(legacy.appearance == .terminalApp)
        // A theme from a newer build must not make the rest of the file unreadable.
        let newer = try JSONDecoder().decode(Preferences.self, from: Data(#"{"appearance":"aurora","shellIntegration":false}"#.utf8))
        #expect(newer.appearance == .terminalApp)
        #expect(!newer.shellIntegration)
    }

    @Test func projectOrderMigratesAndRetainsMixedGroupIdentities() throws {
        let root = try fixture()
        defer { try? fm.removeItem(at: root) }
        let legacy = try JSONDecoder().decode(Preferences.self, from: Data(#"{"shellIntegration":false}"#.utf8))
        #expect(legacy.projectOrder.isEmpty)
        #expect(!legacy.shellIntegration)
        let a = GroupKey.repository(commonDirectory: "/synthetic/雪/.git")
        let b = GroupKey.workspace(UUID(uuidString: "11111111-2222-3333-4444-555555555555")!)
        let c = GroupKey.directory(path: "/synthetic/folder")
        var preferences = populated()
        preferences.projectOrder = [b, a, b, c]
        let store = PreferencesStore(directory: root)
        try store.save(preferences)
        let restored = store.load()
        #expect(restored.projectOrder == [b, a, c])
        #expect(restored.workspaces == preferences.workspaces)
        #expect(restored.collapsedGroups == preferences.collapsedGroups)
    }

    @Test func sessionPositionsMigrateAndNormalizeWithoutDiscardingOtherPreferences() throws {
        let root = try fixture(); defer { try? fm.removeItem(at: root) }
        let legacy = try JSONDecoder().decode(Preferences.self, from: Data(#"{"shellIntegration":false}"#.utf8))
        #expect(legacy.sessionOrder.isEmpty)
        let a = UUID(), b = UUID()
        var value = populated()
        value.sessionOrder = [b, a, b]
        let store = PreferencesStore(directory: root)
        try store.save(value)
        #expect(store.load().sessionOrder == [b, a])
        #expect(store.load().workspaces == value.workspaces)
        #expect(store.load().shellIntegration == value.shellIntegration)
    }

    @Test func missingFileGivesDefaults() throws {
        let root = try fixture()
        defer { try? fm.removeItem(at: root) }
        let directory = root.appendingPathComponent("absent")
        let defaults = PreferencesStore(directory: directory).load()
        #expect(defaults.workspaces.isEmpty && defaults.collapsedGroups.isEmpty && defaults.mutedGroups.isEmpty)
        #expect(defaults.recentDirectories.isEmpty && defaults.lastLaunch == nil && defaults.lastLaunchDirectory == nil)
        #expect(defaults.shellIntegration)
        #expect(defaults.openCodeNativeTabs)
        #expect(!fm.fileExists(atPath: directory.path))
    }

    @Test func filesArePrivate() throws {
        let root = try fixture()
        defer { try? fm.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        try PreferencesStore(directory: directory).save(populated())
        let dir = try fm.attributesOfItem(atPath: directory.path)
        let file = try fm.attributesOfItem(atPath: directory.appendingPathComponent("preferences.json").path)
        #expect((dir[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect((file[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect((file[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid())
    }

    @Test func recentDirectoriesCappedAtTen() throws {
        let root = try fixture()
        defer { try? fm.removeItem(at: root) }
        var value = Preferences()
        value.recentDirectories = ["new", "new", "second"] + (0...12).map { "old-\($0)" } + ["second"]
        let expected = ["new", "second", "old-0", "old-1", "old-2", "old-3", "old-4", "old-5", "old-6", "old-7"]
        #expect(value.recentDirectories == expected)
        #expect(Preferences(recentDirectories: ["b", "a", "b"]).recentDirectories == ["b", "a"])
        let store = PreferencesStore(directory: root)
        try store.save(value)
        #expect(store.load().recentDirectories == expected)
        let legacy = Data(#"{"recentDirectories":["b","a","b","c"]}"#.utf8)
        let decoded = try JSONDecoder().decode(Preferences.self, from: legacy)
        #expect(decoded.recentDirectories == ["b", "a", "c"])
    }

    @Test func promptIsNeverPersistedOrRestored() throws {
        let root = try fixture()
        defer { try? fm.removeItem(at: root) }
        var value = populated()
        value.lastLaunch = HarnessStartup(harness: .claudeCode, firstPrompt: "SENTINEL-PRIVATE-PROMPT")
        let encoded = try JSONEncoder().encode(value)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("SENTINEL-PRIVATE-PROMPT"))
        let store = PreferencesStore(directory: root)
        try store.save(value)
        let file = root.appendingPathComponent("preferences.json")
        let bytes = try Data(contentsOf: file)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("SENTINEL-PRIVATE-PROMPT"))
        #expect(store.load().lastLaunch == HarnessStartup(harness: .claudeCode))
        let malformedPrompt = Data(#"{"lastLaunch":{"harness":"opencode","firstPrompt":{"secret":"SENTINEL-PRIVATE-PROMPT"}}}"#.utf8)
        #expect(try JSONDecoder().decode(Preferences.self, from: malformedPrompt).lastLaunch == HarnessStartup(harness: .opencode))
        let legacy = Data(#"{"lastLaunch":{"harness":"codexCLI","firstPrompt":"SENTINEL-PRIVATE-PROMPT"}}"#.utf8)
        try write(legacy, to: file)
        let loaded = store.load()
        #expect(loaded.lastLaunch == HarnessStartup(harness: .codexCLI))
        try store.save(loaded)
        let rewritten = try Data(contentsOf: file)
        #expect(!String(decoding: rewritten, as: UTF8.self).contains("SENTINEL-PRIVATE-PROMPT"))
    }

    @Test(arguments: [Data([0xff, 0, 0x7b]), Data("{broken".utf8), Data(#"{"shellIntegration":"false"}"#.utf8)])
    func corruptFileIsKeptAsideAndDefaultsLoad(bytes: Data) throws {
        let root = try fixture()
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("preferences.json")
        let backup = root.appendingPathComponent("preferences.json.corrupt")
        try write(bytes, to: file)
        let store = PreferencesStore(directory: root)
        #expect(store.load() == Preferences())
        #expect(!fm.fileExists(atPath: file.path))
        #expect(try Data(contentsOf: backup) == bytes)
        try store.save(populated())
        #expect(store.load() == populated())
        #expect(try Data(contentsOf: backup) == bytes)
    }

    @Test func unreadableFileIsKeptAside() throws {
        let root = try fixture()
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("preferences.json")
        let backup = root.appendingPathComponent("preferences.json.corrupt")
        let bytes = Data("unreadable synthetic bytes".utf8)
        try write(bytes, to: file, mode: 0)
        #expect(PreferencesStore(directory: root).load() == Preferences())
        #expect(!fm.fileExists(atPath: file.path))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        #expect(try Data(contentsOf: backup) == bytes)
    }

    @Test(arguments: ["file", "directory", "symlink", "fifo"])
    func occupiedQuarantinePreservesBothAndRefusesSave(backupKind: String) throws {
        let root = try fixture()
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("preferences.json")
        let backup = root.appendingPathComponent("preferences.json.corrupt")
        let bytes = Data("broken original".utf8)
        try write(bytes, to: file)
        let target = root.appendingPathComponent("quarantine-target")
        try write(Data("previous quarantine".utf8), to: target)
        switch backupKind {
        case "directory":
            try fm.createDirectory(at: backup, withIntermediateDirectories: false)
        case "symlink":
            try fm.createSymbolicLink(at: backup, withDestinationURL: target)
        case "fifo":
            #expect(mkfifo(backup.path, 0o600) == 0)
        default:
            try write(Data("previous quarantine".utf8), to: backup)
        }
        let store = PreferencesStore(directory: root)
        #expect(store.load() == Preferences())
        #expect(throws: (any Error).self) { try store.save(populated()) }
        #expect(throws: (any Error).self) { try PreferencesStore(directory: root).save(populated()) }
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try Data(contentsOf: target) == Data("previous quarantine".utf8))
        if backupKind == "file" { #expect(try Data(contentsOf: backup) == Data("previous quarantine".utf8)) }
    }

    @Test func unavailableQuarantinePreservesUnreadableFile() throws {
        let root = try fixture()
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("preferences.json")
        let backup = root.appendingPathComponent("preferences.json.corrupt")
        let bytes = Data("unreadable original".utf8)
        try write(bytes, to: file, mode: 0)
        try write(Data("previous quarantine".utf8), to: backup)
        let store = PreferencesStore(directory: root)
        #expect(store.load() == Preferences())
        #expect(throws: (any Error).self) { try store.save(populated()) }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try Data(contentsOf: backup) == Data("previous quarantine".utf8))
    }

    @Test func nonwritableDirectoryPreservesBadFileAndRefusesSave() throws {
        let root = try fixture()
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? fm.removeItem(at: root)
        }
        let file = root.appendingPathComponent("preferences.json")
        let bytes = Data("broken original".utf8)
        try write(bytes, to: file)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        let store = PreferencesStore(directory: root)
        #expect(store.load() == Preferences())
        #expect(throws: (any Error).self) { try store.save(populated()) }
        #expect(try Data(contentsOf: file) == bytes)
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("preferences.json.corrupt").path))
    }

    @Test func saveWithoutLoadDoesNotOverwriteCorruptFile() throws {
        let root = try fixture()
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("preferences.json")
        let bytes = Data("broken original".utf8)
        try write(bytes, to: file)
        #expect(throws: (any Error).self) { try PreferencesStore(directory: root).save(populated()) }
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func saveIsAtomic() throws {
        let root = try fixture()
        defer { try? fm.removeItem(at: root) }
        let store = PreferencesStore(directory: root)
        try store.save(Preferences())
        let file = root.appendingPathComponent("preferences.json")
        let original = try Data(contentsOf: file)
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        let before = try fm.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber
        try store.save(populated())
        let after = try fm.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber
        #expect(before != after)
        #expect(try reader.readToEnd() == original)
        #expect(store.load() == populated())
        #expect(try fm.contentsOfDirectory(atPath: root.path) == ["preferences.json"])
    }

    @Test func oversizedFileIsQuarantinedAndOversizedSavePreservesOldFile() throws {
        let root = try fixture()
        defer { try? fm.removeItem(at: root) }
        let store = PreferencesStore(directory: root)
        try store.save(populated())
        let file = root.appendingPathComponent("preferences.json")
        let original = try Data(contentsOf: file)
        var oversized = populated()
        oversized.lastLaunchDirectory = String(repeating: "x", count: 65_537)
        #expect(throws: (any Error).self) { try store.save(oversized) }
        #expect(try Data(contentsOf: file) == original)
        let bytes = Data(repeating: 0x61, count: 65_537)
        try write(bytes, to: file)
        #expect(store.load() == Preferences())
        #expect(try Data(contentsOf: root.appendingPathComponent("preferences.json.corrupt")) == bytes)
    }

    #if canImport(Darwin)
    @Test(arguments: ["symlink", "hardlink", "fifo", "public", "directory"])
    func unsafeFileIsRejectedWithoutTouchingIt(kind: String) throws {
        let root = try fixture()
        defer { try? fm.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("preferences.json")
        let target = root.appendingPathComponent("target")
        let bytes = try JSONEncoder().encode(populated())
        try write(bytes, to: target)
        switch kind {
        case "symlink": try fm.createSymbolicLink(at: file, withDestinationURL: target)
        case "hardlink": try fm.linkItem(at: target, to: file)
        case "fifo": #expect(mkfifo(file.path, 0o600) == 0)
        case "public": try write(bytes, to: file, mode: 0o644)
        default: try fm.createDirectory(at: file, withIntermediateDirectories: false)
        }
        var before = stat()
        #expect(lstat(file.path, &before) == 0)
        let store = PreferencesStore(directory: directory)
        #expect(store.load() == Preferences())
        #expect(throws: (any Error).self) { try store.save(populated()) }
        var after = stat()
        #expect(lstat(file.path, &after) == 0)
        #expect(before.st_ino == after.st_ino && before.st_mode == after.st_mode && before.st_nlink == after.st_nlink)
        #expect(try Data(contentsOf: target) == bytes)
        #expect(!fm.fileExists(atPath: directory.appendingPathComponent("preferences.json.corrupt").path))
    }

    @Test(arguments: ["symlink", "ancestor-symlink", "public", "file"])
    func unsafeDirectoryIsRejected(kind: String) throws {
        let root = try fixture()
        defer { try? fm.removeItem(at: root) }
        let target = root.appendingPathComponent("target")
        try fm.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let entry = root.appendingPathComponent("entry")
        switch kind {
        case "symlink", "ancestor-symlink": try fm.createSymbolicLink(at: entry, withDestinationURL: target)
        case "public": try fm.createDirectory(at: entry, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        default: try write(Data("do not change".utf8), to: entry)
        }
        let directory = kind == "ancestor-symlink" ? entry.appendingPathComponent("store") : entry
        let store = PreferencesStore(directory: directory)
        #expect(store.load() == Preferences())
        #expect(throws: (any Error).self) { try store.save(populated()) }
        #expect(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
    }
    #endif
}
