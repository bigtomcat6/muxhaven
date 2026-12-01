#if canImport(Darwin)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

/// Explicit opt-in fixture created with native-metadata.py; never opens a user's conversations.
@Suite(.timeLimit(.minutes(2)))
struct NativeOpenCodeRetentionTests {
    static let fixturePath = ProcessInfo.processInfo.environment["MUXHAVEN_NATIVE_RECOVERY_FIXTURE"]
    struct Fixture: Decodable { let sessionID: String; let directory: String; let environment: [String: String] }
    @Test(.enabled(if: fixturePath != nil, "Requires an isolated native OpenCode fixture"))
    func nativeResumeAndConfigSurviveHostLoss() async throws {
        let path = try #require(Self.fixturePath)
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let root = URL(fileURLWithPath: path).deletingLastPathComponent()
        let db = FileManager.default.temporaryDirectory.appendingPathComponent("native-retention-db-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: db, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: db) }
        let reference = OpenCodeConfigurationReference(name: "Native fixture", path: try #require(fixture.environment["OPENCODE_CONFIG"]))
        let context = OpenCodeLaunchContext.capture(directory: fixture.directory, environment: fixture.environment)
        let target = OpenCodeResumeContext(sessionID: HarnessSessionID(fixture.sessionID), launch: context, configuration: reference)
        try await OpenCodeRecovery.validate(target, executable: URL(fileURLWithPath: "/opt/homebrew/bin/opencode"), configuration: reference)
        var terminal = TerminalSession(title: "OpenCode", workingDirectory: fixture.directory, harness: .opencode,
            process: .interrupted, openCodeConfiguration: reference, openCodeResume: target, retentionReason: .interrupted)
        terminal.metadata = SessionMetadata(customName: "Retained fixture", pinned: true)
        let store = try SessionStore(directory: db)
        let retained = RetainedSession(generation: UUID(), terminal: terminal)
        try store.save(retained)
        var checkout = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { checkout.deleteLastPathComponent() }
        let owner = try PersistentTerminalHost(local: LocalTerminalHost(configuration: HostConfiguration(
            hookExecutable: checkout.appendingPathComponent(".build/debug/muxhaven-hook"))), store: SessionStore(directory: db))
        let first = try await owner.recover(terminal.id, configuration: reference, operationID: UUID())
        #expect(first.recordID == retained.id)
        #expect(first.id != terminal.id)
        #expect(first.openCodeResume?.sessionID == target.sessionID)
        #expect(first.openCodeConfiguration?.path == reference.path)
        #expect(first.metadata?.customName == "Retained fixture")
        var alive: TerminalSession?
        for _ in 0..<200 {
            alive = await owner.sessions().first
            if alive?.activity?.harness == .opencode { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(alive?.process.isLive == true)
        #expect(alive?.activity?.harness == .opencode)
        try await owner.terminateForQuit([first.id])
        await owner.shutdown()
        let next = try PersistentTerminalHost(local: LocalTerminalHost(configuration: HostConfiguration(
            hookExecutable: checkout.appendingPathComponent(".build/debug/muxhaven-hook"))), store: SessionStore(directory: db))
        // A removed original path must block recovery and leave the same record intact.
        let unavailable = OpenCodeConfigurationReference(name: "Missing", path: root.appendingPathComponent("missing-original.json").path)
        await #expect(throws: TerminalHostError.openCodeConfigurationUnavailable) {
            try await next.recover(first.id, configuration: unavailable, operationID: UUID())
        }
        #expect(await next.sessions().first?.id == first.id)
        let second = try await next.recover(first.id, configuration: reference, operationID: UUID())
        #expect(second.recordID == first.recordID)
        #expect(second.id != first.id)
        #expect(second.openCodeResume?.sessionID == target.sessionID)
        try await next.terminateForQuit([second.id]); await next.shutdown()
    }
}
#endif
