#if canImport(Darwin)
import CSQLite
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

struct RecoveryHistoryFixture {
    let directory: URL
    let alternateDirectory: URL
    let database: URL
    let executable: URL

    init(_ rows: String) throws {
        directory = URL(fileURLWithPath: "/private/tmp/MH-legacy-" + UUID().uuidString)
        alternateDirectory = URL(fileURLWithPath: "/private/tmp/MH-legacy-alternate-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: alternateDirectory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        let data = directory.appendingPathComponent("selected-data/opencode")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        database = data.appendingPathComponent("opencode.db")
        executable = directory.appendingPathComponent("native-fixture")
        var db: OpaquePointer?
        guard sqlite3_open(database.path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(db) }
        let schema = "CREATE TABLE session(id TEXT PRIMARY KEY, parent_id TEXT, project_id TEXT, directory TEXT);"
        let sql = schema + rows
            .replacingOccurrences(of: "$ALTERNATE_DIRECTORY", with: alternateDirectory.path)
            .replacingOccurrences(of: "$DIRECTORY", with: directory.path)
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        try Data("#!/bin/sh\nif [ \"$1\" = --version ]; then printf '1.19.4\\n'; exit 0; fi\nprintf 'forbidden native command' > \"$HOME/forbidden-command\"\nexit 1\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    func target(_ id: String = "ses-child") -> OpenCodeResumeContext {
        OpenCodeResumeContext(sessionID: HarnessSessionID(id), launch: .init(
            workingDirectory: directory.path, home: directory.path, dataHome: directory.appendingPathComponent("selected-data").path))
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: alternateDirectory)
    }
}

/// Writes the same login-shell startup for every shell a fixture can select or
/// the test account may provide. Controlled recovery fixtures use `/bin/bash`;
/// the account shell on GitHub runners is also bash, while a local account may
/// use zsh. A home with only one shell's file would not cover both paths.
func installLoginShellStartup(_ contents: String, in directory: URL) throws {
    for name in [".zshrc", ".zprofile", ".bash_profile", ".profile"] {
        try Data(contents.utf8).write(to: directory.appendingPathComponent(name))
    }
}

/// Fixture-only provider discovery: a fixed shell and a minimal ambient
/// environment. Passing an explicit base keeps ZDOTDIR, HOME and provider paths
/// from the test account out of `HarnessLocator`, while the returned validation
/// still runs the real executable and SQLite recovery checks.
func fixtureRecoveryValidation(
    home: URL
) -> HostRecordUpgradeCoordinator.NativeRecoveryValidation {
    { target, configuration in
        try await PersistentTerminalHost.validateNativeRecovery(
            target, configuration, shell: "/bin/bash",
            baseEnvironment: fixtureRecoveryEnvironment(home: home))
    }
}

func fixtureRecoveryEnvironment(home: URL) -> [String: String] {
    ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "dumb"]
}

/// A target-PTY environment tied to the fixture HOME. Setting ZDOTDIR here also
/// keeps a hostile ambient ZDOTDIR from replacing the fixture's startup.
func fixtureLaunchEnvironment(home: URL) -> [String: String] {
    ["HOME": home.path, "ZDOTDIR": home.path,
     "PATH": home.appendingPathComponent("bin").path + ":/usr/bin:/bin:/usr/sbin:/sbin",
     "BASH_ENV": "", "ENV": "",
     "TERM": "xterm-256color"]
}

struct OpenCodeLegacyRecoveryTests {
    private static let family = """
    INSERT INTO session VALUES('ses-child','ses-middle','project','$DIRECTORY');
    INSERT INTO session VALUES('ses-middle','ses-root','project','$DIRECTORY');
    INSERT INTO session VALUES('ses-root',NULL,'project','$DIRECTORY');
    """

    @Test func savedChildResolvesToVerifiedRootWithoutChangingStorageOrContext() async throws {
        let fixture = try RecoveryHistoryFixture(Self.family); defer { fixture.remove() }
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: fixture.database.path)
        let before = try Data(contentsOf: fixture.database)
        var target = fixture.target()
        target.configuration = .init(name: "Fixture", path: fixture.directory.appendingPathComponent("chosen.json").path)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: target.configuration!.path))
        let proposal = try await OpenCodeRecovery.resolve(target, configuration: target.configuration)
        #expect(proposal.sessionID == HarnessSessionID("ses-root"))
        #expect(proposal.launch == target.launch)
        #expect(proposal.configuration == target.configuration)
        #expect(target.sessionID == HarnessSessionID("ses-child"))
        #expect(try Data(contentsOf: fixture.database) == before)
        #expect(!FileManager.default.fileExists(atPath: fixture.database.path + "-journal"))
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("forbidden-command").path))
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeRecoveryIssue.childConversation.rawValue)) {
            try await OpenCodeRecovery.validate(target, executable: fixture.executable, configuration: target.configuration)
        }
    }

    @Test func rootValidationUsesExactMetadataWithoutEnumeratingHistory() async throws {
        let fixture = try RecoveryHistoryFixture(Self.family); defer { fixture.remove() }
        let target = fixture.target("ses-root")
        let proposal = try await OpenCodeRecovery.resolve(target, configuration: nil)
        #expect(proposal == target)
        try await OpenCodeRecovery.validate(target, executable: fixture.executable, configuration: nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("forbidden-command").path))
    }

    @Test func v1ProposalMovesRestoreToTheConversationsRecordedDirectory() async throws {
        let fixture = try RecoveryHistoryFixture("INSERT INTO session VALUES('ses-root',NULL,'project','$ALTERNATE_DIRECTORY');")
        defer { fixture.remove() }
        let saved = fixture.target("ses-root")
        let proposal = try await OpenCodeRecovery.proposal(saved, executable: fixture.executable, configuration: nil)
        #expect(proposal.original == saved)
        #expect(proposal.resolved.sessionID == saved.sessionID)
        #expect(proposal.resolved.launch.workingDirectory == fixture.alternateDirectory.path)
        #expect(proposal.changesDirectory)
        #expect(proposal.requiresConfirmation)
        #expect(!proposal.requiresRuntimeConfirmation)
    }

    @Test func childProposalChangesConversationAndDirectoryTogether() async throws {
        let fixture = try RecoveryHistoryFixture("""
        INSERT INTO session VALUES('ses-child','ses-root','project','$ALTERNATE_DIRECTORY');
        INSERT INTO session VALUES('ses-root',NULL,'project','$ALTERNATE_DIRECTORY');
        """)
        defer { fixture.remove() }
        let saved = fixture.target("ses-child")
        let proposal = try await OpenCodeRecovery.proposal(saved, executable: fixture.executable, configuration: nil)
        #expect(proposal.original.sessionID == HarnessSessionID("ses-child"))
        #expect(proposal.resolved.sessionID == HarnessSessionID("ses-root"))
        #expect(proposal.resolved.launch.workingDirectory == fixture.alternateDirectory.path)
        #expect(proposal.changesDirectory)
        #expect(proposal.requiresConfirmation)
        #expect(!proposal.requiresRuntimeConfirmation)
    }

    @Test func missingRecordedDirectoryHasDedicatedFailure() async throws {
        let fixture = try RecoveryHistoryFixture("INSERT INTO session VALUES('ses-root',NULL,'project','/synthetic/foreign');")
        defer { fixture.remove() }
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeRecoveryIssue.originalDirectoryUnavailable.rawValue)) {
            try await OpenCodeRecovery.proposal(fixture.target("ses-root"), executable: fixture.executable, configuration: nil)
        }
    }

    @Test func crossDirectoryAncestryIsRejectedByResolveAndProposal() async throws {
        let fixture = try RecoveryHistoryFixture("""
        INSERT INTO session VALUES('ses-child','ses-root','project','$ALTERNATE_DIRECTORY');
        INSERT INTO session VALUES('ses-root',NULL,'project','$DIRECTORY');
        """)
        defer { fixture.remove() }
        let saved = fixture.target("ses-child")
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeRecoveryIssue.directoryMismatch.rawValue)) {
            try await OpenCodeRecovery.resolve(saved, configuration: nil)
        }
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeRecoveryIssue.directoryMismatch.rawValue)) {
            try await OpenCodeRecovery.proposal(saved, executable: fixture.executable, configuration: nil)
        }
    }

    @Test(arguments: [
        ("", "ses-missing", OpenCodeRecoveryIssue.conversationMissing),
        ("INSERT INTO session VALUES('ses-child','ses-missing','project','$DIRECTORY');", "ses-child", .parentMissing),
        ("INSERT INTO session VALUES('ses-child','ses-child','project','$DIRECTORY');", "ses-child", .invalidAncestry),
        ("INSERT INTO session VALUES('ses-child','ses-other','project','$DIRECTORY'); INSERT INTO session VALUES('ses-other','ses-child','project','$DIRECTORY');", "ses-child", .invalidAncestry),
        ("INSERT INTO session VALUES('ses-child','ses-root','project','$DIRECTORY'); INSERT INTO session VALUES('ses-root',NULL,'foreign','$DIRECTORY');", "ses-child", .invalidAncestry),
        ("INSERT INTO session VALUES('ses-child','ses-root','project','$DIRECTORY'); INSERT INTO session VALUES('ses-root',NULL,'project','/synthetic/foreign');", "ses-child", .directoryMismatch),
        ("INSERT INTO session VALUES('ses-child',NULL,'project','/synthetic/foreign');", "ses-child", .directoryMismatch),
        ("INSERT INTO session VALUES('ses-child','invalid parent','project','$DIRECTORY');", "ses-child", .invalidMetadata)
    ])
    func invalidHistoryHasPreciseFailure(rows: String, id: String, issue: OpenCodeRecoveryIssue) async throws {
        let fixture = try RecoveryHistoryFixture(rows); defer { fixture.remove() }
        await #expect(throws: TerminalHostError.launchFailed(issue.rawValue)) {
            try await OpenCodeRecovery.resolve(fixture.target(id), configuration: nil)
        }
    }

    @Test func deepAncestryIsBounded() async throws {
        let rows = (0..<33).map { index in
            "INSERT INTO session VALUES('ses-\(index)',\(index == 32 ? "NULL" : "'ses-\(index + 1)'"),'project','$DIRECTORY');"
        }.joined()
        let fixture = try RecoveryHistoryFixture(rows); defer { fixture.remove() }
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeRecoveryIssue.invalidAncestry.rawValue)) {
            try await OpenCodeRecovery.resolve(fixture.target("ses-0"), configuration: nil)
        }
    }

    @Test func missingNativeDatabaseIsNeverCreated() async throws {
        let fixture = try RecoveryHistoryFixture(""); defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.database)
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeRecoveryIssue.historyUnavailable.rawValue)) {
            try await OpenCodeRecovery.resolve(fixture.target(), configuration: nil)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.database.path))
    }

    @Test(arguments: [":memory:", "relative-missing.db", "/synthetic/missing.db"])
    func unavailableOverridesAreNotGuessed(path: String) async throws {
        let fixture = try RecoveryHistoryFixture(Self.family); defer { fixture.remove() }
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeRecoveryIssue.historyUnavailable.rawValue)) {
            try await OpenCodeRecovery.resolve(fixture.target(), configuration: nil, environment: ["OPENCODE_DB": path])
        }
    }

    @Test(arguments: [false, true])
    func nativeDatabaseOverrideIsHonored(relative: Bool) async throws {
        let fixture = try RecoveryHistoryFixture(Self.family); defer { fixture.remove() }
        let custom = fixture.database.deletingLastPathComponent().appendingPathComponent("custom history.sqlite")
        try FileManager.default.moveItem(at: fixture.database, to: custom)
        let path = relative ? custom.lastPathComponent : custom.path
        let proposal = try await OpenCodeRecovery.resolve(fixture.target(), configuration: nil, environment: ["OPENCODE_DB": path])
        #expect(proposal.sessionID == HarnessSessionID("ses-root"))
        #expect(!FileManager.default.fileExists(atPath: fixture.database.path))
    }

    @Test func cancelledResolutionNeverReturnsAProposal() async throws {
        let fixture = try RecoveryHistoryFixture(Self.family); defer { fixture.remove() }
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await OpenCodeRecovery.resolve(fixture.target(), configuration: nil)
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func symlinkedNativeDatabaseIsRejected() async throws {
        let fixture = try RecoveryHistoryFixture(Self.family); defer { fixture.remove() }
        let original = fixture.directory.appendingPathComponent("original.sqlite")
        try FileManager.default.moveItem(at: fixture.database, to: original)
        try FileManager.default.createSymbolicLink(at: fixture.database, withDestinationURL: original)
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeRecoveryIssue.historyUnavailable.rawValue)) {
            try await OpenCodeRecovery.resolve(fixture.target(), configuration: nil)
        }
    }

    @Test func malformedDatabaseIsNotReportedAsMissingConversation() async throws {
        let fixture = try RecoveryHistoryFixture(""); defer { fixture.remove() }
        try Data("not a database".utf8).write(to: fixture.database)
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeRecoveryIssue.invalidMetadata.rawValue)) {
            try await OpenCodeRecovery.resolve(fixture.target(), configuration: nil)
        }
    }

    @Test func nonDirectoryTargetHasPreciseFailure() async throws {
        let fixture = try RecoveryHistoryFixture(Self.family); defer { fixture.remove() }
        var target = fixture.target()
        target.launch.workingDirectory = fixture.database.path
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeRecoveryIssue.invalidTarget.rawValue)) {
            try await OpenCodeRecovery.resolve(target, configuration: nil)
        }
    }

    @Test(RecoveryShellIsolation(), arguments: [false, true])
    func executableDiscoveryFailureHasARecoveryCategory(shellFails: Bool) async throws {
        let fixture = try RecoveryHistoryFixture(""); defer { fixture.remove() }
        // A private login-shell home cannot find a harness, without consulting global settings.
        try installLoginShellStartup(shellFails ? "exit 4\n" : "PATH=/nonexistent\n",
                                     in: fixture.directory)
        let issue: OpenCodeRecoveryIssue = shellFails ? .discoveryUnavailable : .openCodeUnavailable
        // Use the public validator: the isolated child controls HOME and PATH,
        // so this also checks the production account shell and base environment
        // selection instead of the fixture's injected /bin/bash environment.
        await #expect(throws: TerminalHostError.launchFailed(issue.rawValue)) {
            try await PersistentTerminalHost.validateNativeRecovery(fixture.target("ses-root"), nil)
        }
    }
}
#endif
