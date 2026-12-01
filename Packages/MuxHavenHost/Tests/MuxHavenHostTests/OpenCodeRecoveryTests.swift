import CSQLite
import Dispatch
import Foundation
import Testing
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

struct OpenCodeRecoveryTests {
    @Test func invalidScopedStartPreservesPreviousRecoveryContext() {
        let queue = DispatchQueue(label: "recovery-invalid-start")
        queue.sync {
            let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session, onChange: {})
            let original = OpenCodeLaunchContext(workingDirectory: "/synthetic/original", home: "/synthetic/home")
            router.receive(.openCodeStart(port: 12101, context: original), at: Date())
            router.receive(.openCodeStart(port: 0,
                context: .init(workingDirectory: "/synthetic/replacement", home: "/synthetic/home")), at: Date())
            #expect(router.openCodeLaunchContext == original)
            router.terminalEnded()
        }
    }
    @Test func actualLaunchContextAndValidatedPromptIdentifyRecoveryTarget() {
        let queue = DispatchQueue(label: "recovery-context")
        queue.sync {
            let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session, onChange: {})
            let context = OpenCodeLaunchContext(workingDirectory: "/tmp/changed-directory", home: "/tmp/home", dataHome: "/tmp/other-data")
            router.receive(.openCodeStart(port: 12101, context: context), at: Date())
            for signal in OpenCodeAdapter.parse(OpenCodeFixtures.promptWithoutVariant) { router.receive(signal, at: Date()) }
            #expect(router.openCodeLaunchContext == context)
            #expect(router.activity?.status.boundSession == HarnessSessionID("ses-fixture-1"))
            router.terminalEnded()
        }
    }
    @Test func newHarnessStartDoesNotReuseEarlierOpenCodeContext() {
        let queue = DispatchQueue(label: "recovery-context-clear")
        queue.sync {
            let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session, onChange: {})
            router.receive(.openCodeStart(port: 12101, context: OpenCodeLaunchContext(workingDirectory: "/tmp", home: "/tmp/home")), at: Date())
            router.receive(.end(.opencode, exitStatus: 0), at: Date())
            router.receive(.start(.opencode, port: 12101), at: Date())
            #expect(router.openCodeLaunchContext == nil)
            router.terminalEnded()
        }
    }
    #if canImport(Darwin)
    @Test func savedChildRecoveryTargetIsRejectedWithoutGuessingItsParent() async throws {
        let fixture = try RecoveryHistoryFixture("""
        INSERT INTO session VALUES('ses-child','ses-root','project','$DIRECTORY');
        INSERT INTO session VALUES('ses-root',NULL,'project','$DIRECTORY');
        """)
        defer { fixture.remove() }
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeRecoveryIssue.childConversation.rawValue)) {
            try await OpenCodeRecovery.validate(fixture.target(), executable: fixture.executable, configuration: nil)
        }
    }
    @Test func managedDirectLaunchRecordsResumeBeforeFirstPrompt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MH-managed-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let executable = dir.appendingPathComponent("fixture")
        try Data("#!/bin/sh\nif [ \"$1\" = --version ]; then printf '1.19.4\\n'; exit 0; fi\nexec /bin/sleep 20\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let hook = root.appendingPathComponent(".build/debug/muxhaven-hook")
        let runtime = try HostRuntime(configuration: HostConfiguration(runtimeBase: URL(fileURLWithPath: "/private/tmp")))
        defer { runtime.removeAll() }
        var spec = TerminalLaunchSpec(executable: "/bin/sh", environment: ["HOME":dir.path], workingDirectory: dir.path, title: "fixture", harness: .opencode)
        spec.startup = HarnessStartup(harness: .opencode, resumeSessionID: HarnessSessionID("ses_fixture"))
        let terminal = try HostedTerminal(spec: spec, runtime: runtime, resolvedStartup: executable, openCodeRuntime: try OpenCodeVersionProbe.read(executable: executable, environment: spec.environment, workingDirectory: dir.path, until: .now + .seconds(2)),
            startupArguments: HarnessStartupArguments(try #require(spec.startup)), launchHook: hook)
        #expect(terminal.snapshot().openCodeResume?.sessionID == HarnessSessionID("ses_fixture"))
        #expect(terminal.snapshot().openCodeResume?.launch.workingDirectory == dir.path)
        try terminal.terminate()
    }

    @Test func managedRecoveryIgnoresStartupDirectoryAndStorageOverrides() async throws {
        let dir = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("MH-context-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let executable = dir.appendingPathComponent("opencode"), observed = dir.appendingPathComponent("observed")
        try Data(#"""
        #!/bin/sh
        if [ "$1" = --version ]; then printf '1.19.4\n'; exit 0; fi
        printf '%s\n%s\n' "$PWD" "$XDG_DATA_HOME" > "$TEST_OBSERVED"

        """#.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try Data("cd /private/tmp\nexport XDG_DATA_HOME=/private/tmp/wrong-data\n".utf8).write(to: dir.appendingPathComponent(".zshrc"))
        var checkout = URL(fileURLWithPath: #filePath); for _ in 0..<5 { checkout.deleteLastPathComponent() }
        let hook = checkout.appendingPathComponent(".build/debug/muxhaven-hook")
        let runtime = try HostRuntime(configuration: HostConfiguration(hookExecutable: hook, shellIntegration: true, runtimeBase: URL(fileURLWithPath: "/private/tmp")))
        defer { runtime.removeAll() }
        var spec = TerminalLaunchSpec(executable: "/bin/zsh", arguments: ["-l", "-i"],
            environment: ["HOME": dir.path, "ZDOTDIR": dir.path, "XDG_DATA_HOME": dir.path, "TEST_OBSERVED": observed.path, "PATH": dir.path + ":/usr/bin:/bin"],
            workingDirectory: dir.path, title: "fixture", harness: .opencode,
            startup: HarnessStartup(harness: .opencode, resumeSessionID: HarnessSessionID("ses_fixture")))
        spec.directHarnessStartup = true
        let terminal = try HostedTerminal(spec: spec, runtime: runtime, resolvedStartup: executable, openCodeRuntime: try OpenCodeVersionProbe.read(executable: executable, environment: spec.environment, workingDirectory: dir.path, until: .now + .seconds(2)),
            startupArguments: HarnessStartupArguments(try #require(spec.startup)), launchHook: hook)
        for _ in 0..<100 { if FileManager.default.fileExists(atPath: observed.path) { break }; try await Task.sleep(for: .milliseconds(20)) }
        let values = try String(contentsOf: observed, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(values == [dir.path, dir.path])
        try? terminal.terminate()
    }

    @Test func nativeMetadataValidationRejectsMissingOrWrongProjectSession() async throws {
        let fixture = try RecoveryHistoryFixture("INSERT INTO session VALUES('ses-root',NULL,'project','$DIRECTORY');")
        defer { fixture.remove() }
        var target = fixture.target("ses-root")
        try await OpenCodeRecovery.validate(target, executable: fixture.executable, configuration: nil)
        target.sessionID = HarnessSessionID("ses-missing")
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeRecoveryIssue.conversationMissing.rawValue)) {
            try await OpenCodeRecovery.validate(target, executable: fixture.executable, configuration: nil)
        }
        target.sessionID = HarnessSessionID("ses-root"); target.launch.workingDirectory = "/tmp"
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeRecoveryIssue.directoryMismatch.rawValue)) {
            try await OpenCodeRecovery.validate(target, executable: fixture.executable, configuration: nil)
        }
    }

    @Test func v2MetadataReturnsTheRecordedDirectory() throws {
        let root = URL(fileURLWithPath: "/private/tmp/MH-v2-metadata-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let recorded = root.appendingPathComponent("worktree")
        try FileManager.default.createDirectory(at: recorded, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        let database = root.appendingPathComponent("opencode.db")
        var db: OpaquePointer?
        #expect(sqlite3_open(database.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = "CREATE TABLE session_v2(id TEXT PRIMARY KEY,parent_id TEXT,project_id TEXT,directory TEXT); INSERT INTO session_v2 VALUES('ses-v2',NULL,'project','\(recorded.path)');"
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        let identity = try OpenCodeRecoveryMetadata.root(for: HarnessSessionID("ses-v2"),
            databasePath: database.path, profile: .v2_1_4)
        #expect(identity.sessionID == HarnessSessionID("ses-v2"))
        #expect(identity.directory == recorded.path)
    }
    #endif

}
