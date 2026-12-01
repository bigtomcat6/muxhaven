import Foundation
import CSQLite
import Testing
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

@Suite(.serialized)
struct OpenCodeManagedResumeTests {
    @Test func managedV2ResumeProvesExactIdentityBeforeAllocation() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/mh-resume-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = root.appendingPathComponent("history.db"), binary = root.appendingPathComponent("opencode")
        var database: OpaquePointer?
        #expect(sqlite3_open(db.path, &database) == SQLITE_OK)
        let directory = root.path.replacingOccurrences(of: "'", with: "''")
        #expect(sqlite3_exec(database, "CREATE TABLE session(id TEXT,parent_id TEXT,project_id TEXT,directory TEXT); CREATE TABLE session_v2(id TEXT,parent_id TEXT,project_id TEXT,directory TEXT); INSERT INTO session VALUES('ses-legacy',NULL,'p','\(directory)'); INSERT INTO session_v2 VALUES('ses-old',NULL,'p','\(directory)');", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(database)
        try Data(#"""
        #!/bin/sh
        if [ "$1" = --version ]; then printf '2.1.4\n'; exit 0; fi
        if [ "$1" = debug ]; then printf '%s\n' "${OPENCODE_DB:-$HOME/history.db}"; exit 0; fi
        # Publish only a closed receipt; keep the delay to exercise a slow writer.
        { /bin/sleep 0.1; printf '%s' "${OPENCODE_DB-unset}"; } > "$HOME/spawn-db.tmp"
        /bin/mv "$HOME/spawn-db.tmp" "$HOME/spawn-db"
        exec /bin/sleep 30
        """#.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let shell = root.appendingPathComponent("zsh")
        try Data(("#!/bin/sh\nif [ \"$1\" = -l ] && [ \"$3\" = -c ]; then PATH=\"${0%/*}:/usr/bin:/bin\" exec /bin/sh -c \"$4\"; fi\nexec /bin/zsh \"$@\"\n").utf8).write(to: shell)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        var repository = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { repository.deleteLastPathComponent() }
        let host = LocalTerminalHost(configuration: HostConfiguration(hookExecutable: repository.appendingPathComponent(".build/debug/muxhaven-hook"), runtimeBase: root), monitorSession: .shared,
            environment: ["HOME": root.path, "PATH": root.path + ":/usr/bin:/bin", "OPENCODE_DB": root.appendingPathComponent("conflicting-host.db").path])
        var spec = TerminalLaunchSpec(executable: shell.path, arguments: ["-l", "-i"], environment: ["HOME":root.path, "PATH":root.path + ":/usr/bin:/bin", "MUXHAVEN_OPENCODE_RECOVERY_PROFILE":"v2_1_4"], workingDirectory: root.path, title: "resume", harness: .shell)
        spec.environment["MUXHAVEN_OPENCODE_RECOVERY_VERSION"] = "2.2.0"
        spec.startup = HarnessStartup(harness: .opencode, resumeSessionID: HarnessSessionID("ses-old"))
        do {
            _ = try await host.create(spec)
            Issue.record("A changed recovery runtime allocated a terminal")
            await host.shutdown()
            return
        } catch {
            #expect(error as? TerminalHostError == .launchFailed(OpenCodeRecoveryIssue.runtimeTransition.rawValue))
            #expect(await host.sessions().isEmpty)
        }
        spec.environment.removeValue(forKey: "MUXHAVEN_OPENCODE_RECOVERY_VERSION")
        for direct in [false, true] {
            spec.directHarnessStartup = direct
            for id in ["ses-missing", "ses-legacy"] {
                spec.startup = HarnessStartup(harness: .opencode, resumeSessionID: HarnessSessionID(id))
                await #expect(throws: TerminalHostError.launchFailed(OpenCodeRecoveryIssue.conversationMissing.rawValue)) { try await host.create(spec) }
                #expect(await host.sessions().isEmpty)
            }
        }
        spec.startup = HarnessStartup(harness: .opencode, resumeSessionID: HarnessSessionID("ses-old"))
        do {
            let created = try await host.create(spec)
            let deadline = ContinuousClock.now + .seconds(3)
            while !FileManager.default.fileExists(atPath: root.appendingPathComponent("spawn-db").path), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(try String(contentsOf: root.appendingPathComponent("spawn-db"), encoding: .utf8) == "unset")
            try await host.terminate(created.id)
        } catch { await host.shutdown(); throw error }
        await host.shutdown()
    }
}
