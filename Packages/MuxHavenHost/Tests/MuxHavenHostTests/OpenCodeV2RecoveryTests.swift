import Foundation
import CSQLite
import Testing
import MuxHavenCore
@testable import MuxHavenHost

struct OpenCodeV2RecoveryTests {
    private func fixture(_ operation: (URL, URL, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = root.appendingPathComponent("history.db"), binary = root.appendingPathComponent("native CLI")
        let script = #"""
        #!/bin/sh
        if [ "$1" = --version ]; then printf '2.1.4\n'; exit 0; fi
        if [ "$1" = debug ] && [ "$2" = paths ] && [ "$3" = db ]; then printf '%s\n' "$OPENCODE_DB"; exit 0; fi
        printf unexpected > "$HOME/unexpected"
        exit 77
        """#
        try Data(script.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        var database: OpaquePointer?
        #expect(sqlite3_open(db.path, &database) == SQLITE_OK)
        defer { sqlite3_close(database) }
        let directory = root.path.replacingOccurrences(of: "'", with: "''")
        let sql = "CREATE TABLE session(id TEXT PRIMARY KEY,parent_id TEXT,project_id TEXT,directory TEXT); CREATE TABLE session_v2(id TEXT PRIMARY KEY,parent_id TEXT,project_id TEXT,directory TEXT); INSERT INTO session VALUES('ses-legacy',NULL,'project','\(directory)'); INSERT INTO session_v2 VALUES('ses-root',NULL,'project','\(directory)'); INSERT INTO session_v2 VALUES('ses-child','ses-root','project','\(directory)');"
        #expect(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
        for n in 0..<101 { #expect(sqlite3_exec(database, "INSERT INTO session_v2 VALUES('ses-new-\(n)',NULL,'project','\(directory)')", nil, nil, nil) == SQLITE_OK) }
        try await operation(root, db, binary)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("unexpected").path))
    }

    @Test func v2ExactLookupAndRuntimeTransitionRequireExplicitConfirmation() async throws {
        try await fixture { root, db, binary in
            var launch = OpenCodeLaunchContext(workingDirectory: root.path, home: root.path)
            launch.databaseOverride = db.path
            let saved = OpenCodeResumeContext(sessionID: HarnessSessionID("ses-child"), launch: launch)
            let before = try Data(contentsOf: db)
            let proposal = try await OpenCodeRecovery.proposal(saved, executable: binary, configuration: nil)
            #expect(proposal.original == saved)
            #expect(proposal.resolved.sessionID == HarnessSessionID("ses-root"))
            #expect(proposal.requiresRuntimeConfirmation && proposal.requiresConfirmation)
            #expect(proposal.resolved.launch.profile == .v2_1_4)
            await #expect(throws: (any Error).self) { try await OpenCodeRecovery.validate(saved, executable: binary, configuration: nil) }
            try await OpenCodeRecovery.validate(proposal.resolved, executable: binary, configuration: nil)
            #expect(try Data(contentsOf: db) == before)
        }
    }

    @Test func v1LeftoverCannotBecomeV2Identity() async throws {
        try await fixture { root, db, binary in
            var launch = OpenCodeLaunchContext(workingDirectory: root.path, home: root.path)
            launch.databaseOverride = db.path
            let saved = OpenCodeResumeContext(sessionID: HarnessSessionID("ses-legacy"), launch: launch)
            await #expect(throws: TerminalHostError.launchFailed(OpenCodeRecoveryIssue.conversationMissing.rawValue)) {
                try await OpenCodeRecovery.proposal(saved, executable: binary, configuration: nil)
            }
        }
    }

    @Test func upgrading214To220RequiresAnExactVerifiedRecoveryProposal() async throws {
        try await fixture { root, db, binary in
            let script = try String(contentsOf: binary, encoding: .utf8).replacingOccurrences(of: "2.1.4", with: "2.2.0")
            try Data(script.utf8).write(to: binary)
            var launch = OpenCodeLaunchContext(workingDirectory: root.path, home: root.path)
            launch.databaseOverride = db.path; launch.profile = .v2_1_4; launch.reportedVersion = "2.1.4"
            let saved = OpenCodeResumeContext(sessionID: HarnessSessionID("ses-root"), launch: launch)
            let before = try Data(contentsOf: db)
            let proposal = try await OpenCodeRecovery.proposal(saved, executable: binary, configuration: nil)
            #expect(proposal.resolved.sessionID == saved.sessionID)
            #expect(proposal.resolved.launch.profile == .v2_1_4)
            #expect(proposal.resolved.launch.reportedVersion == "2.2.0")
            #expect(proposal.requiresRuntimeConfirmation)
            await #expect(throws: (any Error).self) { try await OpenCodeRecovery.validate(saved, executable: binary, configuration: nil) }
            try await OpenCodeRecovery.validate(proposal.resolved, executable: binary, configuration: nil)
            #expect(try Data(contentsOf: db) == before)
        }
    }

    @Test func returningFrom220To214StillRequiresRuntimeConfirmation() async throws {
        try await fixture { root, db, binary in
            var launch = OpenCodeLaunchContext(workingDirectory: root.path, home: root.path)
            launch.databaseOverride = db.path; launch.profile = .v2_1_4; launch.reportedVersion = "2.2.0"
            let saved = OpenCodeResumeContext(sessionID: HarnessSessionID("ses-root"), launch: launch)
            let proposal = try await OpenCodeRecovery.proposal(saved, executable: binary, configuration: nil)
            #expect(proposal.requiresRuntimeConfirmation)
            #expect(proposal.resolved.launch.reportedVersion == "2.1.4")
            await #expect(throws: (any Error).self) { try await OpenCodeRecovery.validate(saved, executable: binary, configuration: nil) }
        }
    }

    @Test func v2DowngradeAndNonFilesystemPathsAreRefused() async throws {
        try await fixture { root, db, binary in
            var launch = OpenCodeLaunchContext(workingDirectory: root.path, home: root.path)
            launch.databaseOverride = ":memory:"
            let saved = OpenCodeResumeContext(sessionID: HarnessSessionID("ses-root"), launch: launch)
            await #expect(throws: (any Error).self) { try await OpenCodeRecovery.proposal(saved, executable: binary, configuration: nil) }
            launch.databaseOverride = db.path; launch.profile = .v2_1_4; launch.reportedVersion = "2.1.4"
            try Data("#!/bin/sh\nprintf '1.19.4\\n'\n".utf8).write(to: binary)
            await #expect(throws: TerminalHostError.launchFailed(OpenCodeRecoveryIssue.runtimeDowngrade.rawValue)) {
                try await OpenCodeRecovery.proposal(OpenCodeResumeContext(sessionID: HarnessSessionID("ses-root"), launch: launch), executable: binary, configuration: nil)
            }
        }
    }
}
