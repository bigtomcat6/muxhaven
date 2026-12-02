import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// The main window's look. The default follows the system Terminal app's profile.
public enum AppearanceTheme: String, Codable, Sendable, CaseIterable {
    case terminalApp, nightSlate
}

/// Launch choices are persisted without prompts; this is intentionally not a secret-bearing round trip.
public struct Preferences: Codable, Equatable, Sendable {
    public var workspaces: [Workspace]
    public var collapsedGroups: Set<GroupKey>
    public var mutedGroups: Set<GroupKey>
    /// Stable project positions, including groups temporarily absent from a catalogue page.
    public var projectOrder: [GroupKey] {
        didSet { projectOrder = Self.uniqueGroups(projectOrder) }
    }
    /// Manual session positions use retained record identities, falling back to terminal IDs.
    /// Missing records stay here so pagination and recovery preserve their placement.
    public var sessionOrder: [UUID] {
        didSet { sessionOrder = Self.uniqueSessions(sessionOrder) }
    }
    /// Callers supply newest first; the first occurrence wins.
    public var recentDirectories: [String] {
        didSet { recentDirectories = Self.recents(recentDirectories) }
    }
    public var externalEditorBundleIdentifier: String?
    public var lastLaunch: HarnessStartup?
    public var lastLaunchDirectory: String?
    public var shellIntegration: Bool
    /// When on, the app's toolbar strip replaces OpenCode's own tab bar for an eligible terminal.
    public var openCodeNativeTabs: Bool
    /// The surface a newly created OpenCode session uses. Existing sessions, shell starts
    /// and recovery keep their own surface; this choice only applies to new OpenCode tabs.
    public var openCodeNewTabSurface: OpenCodeSurface
    /// When on, the background Host prevents idle system sleep while any terminal reports
    /// a harness working. The Host reads this shared preference while it runs.
    public var preventIdleSleep: Bool
    public var openCodeConfigurations: [OpenCodeConfigurationReference]
    public var lastOpenCodeConfigurationID: UUID?
    public var recentSessionRecords: [UUID] {
        didSet { recentSessionRecords = Self.recentRecords(recentSessionRecords) }
    }
    /// Immutable identities of retired Host builds whose ended catalogue rows
    /// are hidden from presentation. One entry covers every catalogue page,
    /// loaded or not. The presentation layer rechecks the current route owner,
    /// so a record that later runs or moves to another Host becomes visible again.
    public var hiddenRetiredHostIDs: Set<UUID>
    public var appearance: AppearanceTheme

    public init(
        workspaces: [Workspace] = [], collapsedGroups: Set<GroupKey> = [], mutedGroups: Set<GroupKey> = [],
        recentDirectories: [String] = [], lastLaunch: HarnessStartup? = nil,
        lastLaunchDirectory: String? = nil, shellIntegration: Bool = true,
        openCodeNativeTabs: Bool = true, openCodeNewTabSurface: OpenCodeSurface = .conversation,
        preventIdleSleep: Bool = true,
        openCodeConfigurations: [OpenCodeConfigurationReference] = [], lastOpenCodeConfigurationID: UUID? = nil,
        projectOrder: [GroupKey] = [], sessionOrder: [UUID] = [], recentSessionRecords: [UUID] = [], externalEditorBundleIdentifier: String? = nil,
        hiddenRetiredHostIDs: Set<UUID> = [], appearance: AppearanceTheme = .terminalApp
    ) {
        self.externalEditorBundleIdentifier = externalEditorBundleIdentifier
        self.workspaces = workspaces
        self.collapsedGroups = collapsedGroups
        self.mutedGroups = mutedGroups
        self.projectOrder = Self.uniqueGroups(projectOrder)
        self.sessionOrder = Self.uniqueSessions(sessionOrder)
        self.recentDirectories = Self.recents(recentDirectories)
        self.lastLaunch = lastLaunch
        self.lastLaunchDirectory = lastLaunchDirectory
        self.shellIntegration = shellIntegration
        self.openCodeNativeTabs = openCodeNativeTabs
        self.openCodeNewTabSurface = openCodeNewTabSurface
        self.preventIdleSleep = preventIdleSleep
        self.openCodeConfigurations = openCodeConfigurations
        self.lastOpenCodeConfigurationID = lastOpenCodeConfigurationID
        self.recentSessionRecords = Self.recentRecords(recentSessionRecords)
        self.hiddenRetiredHostIDs = hiddenRetiredHostIDs
        self.appearance = appearance
    }

    private static func recents(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for path in paths where seen.insert(path).inserted {
            result.append(path)
            if result.count == 10 { break }
        }
        return result
    }

    private static func uniqueGroups(_ keys: [GroupKey]) -> [GroupKey] {
        var seen = Set<GroupKey>()
        return keys.filter { seen.insert($0).inserted }
    }

    private static func uniqueSessions(_ ids: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        return ids.filter { seen.insert($0).inserted }
    }

    private static func recentRecords(_ ids: [UUID]) -> [UUID] {
        Array(uniqueSessions(ids).prefix(20))
    }

    private enum CodingKeys: String, CodingKey {
        case externalEditorBundleIdentifier, workspaces, collapsedGroups, mutedGroups, projectOrder, sessionOrder, recentSessionRecords, hiddenRetiredHostIDs, recentDirectories, lastLaunch, lastLaunchDirectory, shellIntegration, openCodeNativeTabs, openCodeNewTabSurface, preventIdleSleep, openCodeConfigurations, lastOpenCodeConfigurationID, appearance
    }

    // Decode only the harness, ignoring even a legacy or malformed firstPrompt value.
    private struct LaunchChoice: Codable {
        let harness: HarnessKind
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            workspaces: try values.decodeIfPresent([Workspace].self, forKey: .workspaces) ?? [],
            collapsedGroups: try values.decodeIfPresent(Set<GroupKey>.self, forKey: .collapsedGroups) ?? [],
            mutedGroups: try values.decodeIfPresent(Set<GroupKey>.self, forKey: .mutedGroups) ?? [],
            recentDirectories: try values.decodeIfPresent([String].self, forKey: .recentDirectories) ?? [],
            lastLaunch: try values.decodeIfPresent(LaunchChoice.self, forKey: .lastLaunch).map { HarnessStartup(harness: $0.harness) },
            lastLaunchDirectory: try values.decodeIfPresent(String.self, forKey: .lastLaunchDirectory),
            shellIntegration: try values.decodeIfPresent(Bool.self, forKey: .shellIntegration) ?? true,
            openCodeNativeTabs: try values.decodeIfPresent(Bool.self, forKey: .openCodeNativeTabs) ?? true,
            // Read as text so a surface from a newer build falls back to the GUI default
            // instead of making the rest of the preferences unreadable.
            openCodeNewTabSurface: try values.decodeIfPresent(String.self, forKey: .openCodeNewTabSurface)
                .flatMap(OpenCodeSurface.init(rawValue:)) ?? .conversation,
            preventIdleSleep: try values.decodeIfPresent(Bool.self, forKey: .preventIdleSleep) ?? true,
            openCodeConfigurations: try values.decodeIfPresent([OpenCodeConfigurationReference].self, forKey: .openCodeConfigurations) ?? [],
            lastOpenCodeConfigurationID: try values.decodeIfPresent(UUID.self, forKey: .lastOpenCodeConfigurationID),
            projectOrder: try values.decodeIfPresent([GroupKey].self, forKey: .projectOrder) ?? [],
            sessionOrder: try values.decodeIfPresent([UUID].self, forKey: .sessionOrder) ?? [],
            recentSessionRecords: try values.decodeIfPresent([UUID].self, forKey: .recentSessionRecords) ?? [],
            externalEditorBundleIdentifier: try values.decodeIfPresent(String.self, forKey: .externalEditorBundleIdentifier),
            hiddenRetiredHostIDs: try values.decodeIfPresent(Set<UUID>.self, forKey: .hiddenRetiredHostIDs) ?? [],
            // Read as text so a theme from a newer build falls back instead of failing the file.
            appearance: try values.decodeIfPresent(String.self, forKey: .appearance).flatMap(AppearanceTheme.init) ?? .terminalApp
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(externalEditorBundleIdentifier, forKey: .externalEditorBundleIdentifier)
        try values.encode(workspaces, forKey: .workspaces)
        try values.encode(collapsedGroups, forKey: .collapsedGroups)
        try values.encode(mutedGroups, forKey: .mutedGroups)
        try values.encode(Self.uniqueGroups(projectOrder), forKey: .projectOrder)
        try values.encode(Self.uniqueSessions(sessionOrder), forKey: .sessionOrder)
        try values.encode(Self.recentRecords(recentSessionRecords), forKey: .recentSessionRecords)
        try values.encode(hiddenRetiredHostIDs, forKey: .hiddenRetiredHostIDs)
        try values.encode(Self.recents(recentDirectories), forKey: .recentDirectories)
        try values.encodeIfPresent(lastLaunch.map { LaunchChoice(harness: $0.harness) }, forKey: .lastLaunch)
        try values.encodeIfPresent(lastLaunchDirectory, forKey: .lastLaunchDirectory)
        try values.encode(shellIntegration, forKey: .shellIntegration)
        try values.encode(openCodeNativeTabs, forKey: .openCodeNativeTabs)
        try values.encode(openCodeNewTabSurface, forKey: .openCodeNewTabSurface)
        try values.encode(preventIdleSleep, forKey: .preventIdleSleep)
        try values.encode(openCodeConfigurations, forKey: .openCodeConfigurations)
        try values.encodeIfPresent(lastOpenCodeConfigurationID, forKey: .lastOpenCodeConfigurationID)
        try values.encode(appearance, forKey: .appearance)
    }
}

/// The caller supplies Application Support in the app, and an owned temporary directory in tests.
/// Load never creates directories. Unsafe entries are left untouched; failed quarantine blocks saves.
public struct PreferencesStore: Sendable {
    /// Distinguishes verified absence from an unreadable or invalid file.
    public enum LoadResult: Sendable, Equatable {
        case loaded(Preferences)
        case missing
        case failed
    }

    private let directory: URL

    public init(directory: URL) { self.directory = directory }

    public func load() -> Preferences {
        switch read(quarantineInvalid: true) {
        case .loaded(let preferences): return preferences
        case .missing, .failed: return Preferences()
        }
    }

    /// Unlike `load()`, a poll leaves invalid files in place so the next read
    /// doesn't mistake an error for a missing preference.
    public func loadResult() -> LoadResult { read(quarantineInvalid: false) }

    /// Read the operator's separate file so even an in-flight desktop save
    /// cannot overwrite a toggle. Any missing, unsafe or malformed input is off.
    package func loadAgentMessagingPeerAnswers() -> Bool {
        #if canImport(Darwin)
        do {
            let folder = try PreferencesDirectory(directory, create: false)
            let setting = try folder.readFile("agent-messaging-peer-answers", maximumBytes: 6) {
                $0 == Data("true\n".utf8)
            }
            if case .valid(true, _) = setting { return true }
        } catch { return false }
        #endif
        return false
    }

    private func read(quarantineInvalid: Bool) -> LoadResult {
        #if canImport(Darwin)
        let folder: PreferencesDirectory
        do { folder = try PreferencesDirectory(directory, create: false) }
        catch PreferencesError.missingDirectory { return .missing }
        catch { return .failed }
        do {
            switch try folder.readPreferences() {
            case .missing:
                try folder.validateIdentity()
                return try folder.info(PreferencesDirectory.filename) == nil ? .missing : .failed
            case .valid(let preferences, _): return .loaded(preferences)
            case .invalid(let identity):
                guard quarantineInvalid else { return .failed }
                // Exclusive rename preserves the bytes and never replaces an earlier quarantine.
                try folder.validateIdentity()
                guard let current = try folder.info(PreferencesDirectory.filename),
                      folder.sameFile(identity, current) else { return .failed }
                _ = renameatx_np(folder.fd, PreferencesDirectory.filename, folder.fd,
                                 "preferences.json.corrupt", UInt32(RENAME_EXCL))
                return .failed
            }
        } catch { return .failed }
        #else
        return .failed
        #endif
    }

    public func save(_ preferences: Preferences) throws {
        #if canImport(Darwin)
        let bytes = try JSONEncoder().encode(preferences)
        guard bytes.count <= PreferencesDirectory.maximumBytes else { throw PreferencesError.tooLarge }
        let folder = try PreferencesDirectory(directory, create: true)
        let previous: stat?
        switch try folder.readPreferences() {
        case .missing: previous = nil
        case .valid(_, let identity): previous = identity
        case .invalid: throw PreferencesError.invalidFile
        }
        try folder.write(bytes, replacing: previous)
        #else
        throw PreferencesError.unsupportedPlatform
        #endif
    }
}

private enum PreferencesError: Error {
    case missingDirectory, unsafeEntry, invalidFile, tooLarge, io, unsupportedPlatform
}

#if canImport(Darwin)
/// Uses the same pinned-directory/no-follow pattern as the ingress writers, without a Core dependency on Ingress.
private final class PreferencesDirectory {
    static let filename = "preferences.json"
    static let maximumBytes = 65_536
    let fd: Int32
    private let url: URL

    init(_ requested: URL, create: Bool) throws {
        guard requested.isFileURL, !requested.path.utf8.contains(0), !requested.absoluteString.contains("%00"),
              requested.path != "/" else { throw PreferencesError.unsafeEntry }
        let name = requested.lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else { throw PreferencesError.unsafeEntry }
        // Permit only the OS-owned /var and /tmp aliases, not user-controlled ancestor links.
        var prefix = ""
        for part in requested.deletingLastPathComponent().pathComponents {
            prefix = (prefix as NSString).appendingPathComponent(part)
            var info = stat()
            guard lstat(prefix, &info) == 0 else { throw PreferencesError.unsafeEntry }
            if info.st_mode & S_IFMT == S_IFLNK {
                guard info.st_uid == 0, prefix == "/var" || prefix == "/tmp" else { throw PreferencesError.unsafeEntry }
            }
        }
        guard let resolved = realpath(requested.deletingLastPathComponent().path, nil) else { throw PreferencesError.unsafeEntry }
        let parent = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        free(resolved)
        var parentFD = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parentFD >= 0 else { throw PreferencesError.io }
        defer { close(parentFD) }
        for part in parent.pathComponents where part != "/" {
            let next = openat(parentFD, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw PreferencesError.unsafeEntry }
            close(parentFD); parentFD = next
            var info = stat()
            guard fstat(parentFD, &info) == 0, info.st_uid == 0 || info.st_uid == geteuid(),
                  info.st_mode & 0o022 == 0 || (info.st_uid == 0 && info.st_mode & S_ISVTX != 0) else {
                throw PreferencesError.unsafeEntry
            }
        }
        if create && mkdirat(parentFD, name, 0o700) != 0 && errno != EEXIST { throw PreferencesError.io }
        var before = stat()
        if fstatat(parentFD, name, &before, AT_SYMLINK_NOFOLLOW) != 0 {
            guard !create, errno == ENOENT else { throw PreferencesError.unsafeEntry }
            var pinned = stat(), current = stat()
            guard fstat(parentFD, &pinned) == 0, lstat(parent.path, &current) == 0,
                  pinned.st_dev == current.st_dev, pinned.st_ino == current.st_ino else {
                throw PreferencesError.unsafeEntry
            }
            throw PreferencesError.missingDirectory
        }
        guard before.st_mode & S_IFMT == S_IFDIR, before.st_uid == geteuid(),
              before.st_mode & 0o7777 == 0o700 else { throw PreferencesError.unsafeEntry }
        let opened = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0 else { throw PreferencesError.unsafeEntry }
        var after = stat()
        guard fstat(opened, &after) == 0, after.st_dev == before.st_dev, after.st_ino == before.st_ino,
              after.st_uid == geteuid(), after.st_mode & 0o7777 == 0o700 else {
            close(opened); throw PreferencesError.unsafeEntry
        }
        fd = opened
        url = parent.appendingPathComponent(name, isDirectory: true)
    }

    deinit { close(fd) }

    func info(_ name: String) throws -> stat? {
        var value = stat()
        if fstatat(fd, name, &value, AT_SYMLINK_NOFOLLOW) == 0 { return value }
        guard errno == ENOENT else { throw PreferencesError.io }
        return nil
    }

    func sameFile(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_uid == b.st_uid && a.st_mode == b.st_mode
            && a.st_nlink == b.st_nlink && a.st_size == b.st_size
            && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
            && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }

    func validateIdentity() throws {
        let current = try PreferencesDirectory(url, create: false)
        var a = stat(), b = stat()
        guard fstat(fd, &a) == 0, fstat(current.fd, &b) == 0,
              a.st_dev == b.st_dev, a.st_ino == b.st_ino else { throw PreferencesError.unsafeEntry }
    }

    enum Contents<Value> {
        case missing, valid(Value, stat), invalid(stat)
    }

    func readPreferences() throws -> Contents<Preferences> {
        try readFile(Self.filename, maximumBytes: Self.maximumBytes) {
            try? JSONDecoder().decode(Preferences.self, from: $0)
        }
    }

    func readFile<Value>(_ name: String, maximumBytes: Int, decode: (Data) -> Value?) throws -> Contents<Value> {
        guard let before = try info(name) else { return .missing }
        guard before.st_mode & S_IFMT == S_IFREG, before.st_uid == geteuid(), before.st_nlink == 1,
              before.st_mode & 0o7077 == 0 else { throw PreferencesError.unsafeEntry }
        guard before.st_mode & 0o7777 == 0o600, before.st_size >= 0,
              before.st_size <= maximumBytes else { return .invalid(before) }
        let input = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { return .invalid(before) }
        defer { close(input) }
        var opened = stat()
        guard fstat(input, &opened) == 0, sameFile(before, opened) else { throw PreferencesError.unsafeEntry }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: min(8_192, maximumBytes + 1))
        while bytes.count <= maximumBytes {
            let count = Darwin.read(input, &buffer, min(buffer.count, maximumBytes + 1 - bytes.count))
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { return .invalid(before) }
            if count == 0 { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        var after = stat()
        guard fstat(input, &after) == 0, sameFile(before, after),
              let entry = try info(name), sameFile(before, entry) else { throw PreferencesError.unsafeEntry }
        guard bytes.count <= maximumBytes, let value = decode(bytes) else { return .invalid(before) }
        try validateIdentity()
        return .valid(value, before)
    }

    func write(_ bytes: Data, replacing previous: stat?) throws {
        try validateIdentity()
        let temporary = ".preferences-" + UUID().uuidString
        let output = openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw PreferencesError.io }
        defer { close(output) }
        var identity = stat()
        guard fchmod(output, 0o600) == 0, fstat(output, &identity) == 0,
              identity.st_mode & S_IFMT == S_IFREG, identity.st_uid == geteuid(), identity.st_nlink == 1 else {
            throw PreferencesError.unsafeEntry
        }
        defer {
            var entry = stat()
            if fstatat(fd, temporary, &entry, AT_SYMLINK_NOFOLLOW) == 0,
               entry.st_dev == identity.st_dev, entry.st_ino == identity.st_ino {
                _ = unlinkat(fd, temporary, 0)
            }
        }
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes { Darwin.write(output, $0.baseAddress!.advanced(by: offset), $0.count - offset) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw PreferencesError.io }
            offset += count
        }
        guard fsync(output) == 0, fstat(output, &identity) == 0, identity.st_size == bytes.count,
              identity.st_nlink == 1, identity.st_mode & 0o7777 == 0o600,
              let staged = try info(temporary), sameFile(identity, staged) else { throw PreferencesError.unsafeEntry }
        try validateIdentity()
        let destination = try info(Self.filename)
        if let previous {
            guard let destination, sameFile(previous, destination) else { throw PreferencesError.unsafeEntry }
            guard renameat(fd, temporary, fd, Self.filename) == 0 else { throw PreferencesError.io }
        } else {
            guard destination == nil,
                  renameatx_np(fd, temporary, fd, Self.filename, UInt32(RENAME_EXCL)) == 0 else { throw PreferencesError.unsafeEntry }
        }
    }
}
#endif
