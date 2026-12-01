#if canImport(Darwin)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(.timeLimit(.minutes(1)))
struct PersistentTerminalHostTests {
    func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MH-persist-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }
    @Test func pinMutationDoesNotEraseUnreadOutcome() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        var terminal = TerminalSession(title: "Shell", workingDirectory: "/tmp", harness: .shell, process: .exited(code: 0))
        terminal.metadata = SessionMetadata(read: ReadState(unreadSince: Date(timeIntervalSince1970: 123)))
        let record = RetainedSession(generation: UUID(), terminal: terminal)
        try store.save(record)
        let host = try PersistentTerminalHost(local: LocalTerminalHost(), store: store)
        try await host.mutateMetadata(terminal.id, mutation: .pin(true))
        let saved = try #require(await host.sessions().first)
        #expect(saved.metadata?.pinned == true)
        #expect(saved.metadata?.read.unreadSince == terminal.metadata?.read.unreadSince)
        try await host.mutateMetadata(terminal.id, mutation: .acknowledge(unreadSince: Date(timeIntervalSince1970: 122), attentionSequence: 0))
        #expect(await host.sessions().first?.metadata?.read.unreadSince != nil)
        await host.shutdown()
    }
    @Test func recoveryKeepsRecordAndDuplicateOperationDoesNotSpawnTwice() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let host = try PersistentTerminalHost(local: LocalTerminalHost(), store: SessionStore(directory: dir))
        let original = try await host.create(TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp", title: "fixture", harness: .shell))
        try await host.terminateForQuit([original.id])
        let operation = UUID()
        async let a = host.recover(original.id, configuration: nil, operationID: operation)
        async let b = host.recover(original.id, configuration: nil, operationID: operation)
        let (first, second) = try await (a, b)
        #expect(first.id == second.id)
        #expect(first.id != original.id)
        #expect(first.recordID == original.recordID)
        #expect(await host.sessions().count == 1)
        #expect(first.process.isLive)
        try await host.terminateForQuit([first.id])
        await host.shutdown()
    }
    @Test func durableCatalogueDoesNotJournalAttentionOrCommandTitles() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        let host = try PersistentTerminalHost(local: LocalTerminalHost(), store: store)
        var status = TerminalStatusTracker().current
        status.attention = "synthetic-secret-in-tool-command"
        status.attentionSequence = 7
        let terminal = TerminalSession(title: "synthetic-secret-in-shell-title", workingDirectory: "/tmp", harness: .shell,
            activity: HarnessActivity(harness: .opencode, capabilities: [], status: status), process: .exited(code: 0))
        let record = RetainedSession(generation: host.generation, terminal: terminal)
        try await host.persist(record)
        let saved = try #require(try store.record(id: record.id))
        let bytes = try JSONEncoder().encode(saved)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("synthetic-secret"))
        #expect(saved.terminal.activity?.status.attentionSequence == 7)
        await host.shutdown()
    }

    @Test func staleClaudePublicationCannotOverwriteDurableSuccessor() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        let host = try PersistentTerminalHost(local: LocalTerminalHost(), store: store)
        let first = HarnessSessionID("00000000-0000-4000-8000-000000000001")
        let second = HarnessSessionID("00000000-0000-4000-8000-000000000002")
        let original = ClaudeCodeSession(sessionID: first, transcriptPath: "/tmp/\(first.rawValue).jsonl",
                                         title: "First prompt", state: .running)
        let successor = ClaudeCodeSession(sessionID: second, transcriptPath: "/tmp/\(second.rawValue).jsonl",
                                          title: "Successor prompt", state: .idle)
        let record = RetainedSession(generation: host.generation,
            terminal: TerminalSession(title: "Claude", workingDirectory: "/tmp", harness: .claudeCode,
                                      harnessSessionID: first, claudeCodeSession: original))
        try store.save(record)
        var current = record.terminal
        current.harnessSessionID = second
        current.claudeCodeSession = successor
        _ = try await host.commitSourceFactObservation(
            .init(session: current, stamp: 2, processEndObserved: false), terminalID: current.id)
        #expect(try store.record(id: record.id)?.terminal.claudeCodeSession == successor)

        var delayed = record.terminal
        delayed.process = .exited(code: 0)
        _ = try await host.commitSourceFactObservation(
            .init(session: delayed, stamp: 1, processEndObserved: false), terminalID: current.id)
        let saved = try #require(try store.record(id: record.id)).terminal
        #expect(saved.process == .exited(code: 0))
        #expect(saved.harnessSessionID == second)
        #expect(saved.claudeCodeSession == successor)
        await host.shutdown()
    }
    @Test func historyCannotRestoreLiveTabs() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        let host = try PersistentTerminalHost(local: LocalTerminalHost(), store: store)
        var terminal = TerminalSession(title: "OpenCode", workingDirectory: "/tmp", harness: .opencode, process: .exited(code: 0))
        let bridge = UUID()
        terminal.openCodeNativeTabs = .init(bridgeID: bridge, reportSequence: 1,
            snapshot: .init(layoutGeneration: 1, enabled: true, route: .home,
                tabs: [.init(sessionID: .init("ses-fixture"), title: "synthetic-private-tab", active: false, busy: false, attention: false)],
                canCreate: true, canReopen: false, complete: true), controlsAvailable: true, presentation: .external)
        terminal.openCodeAttention = .init(bridgeID: bridge, scopeGeneration: 1, complete: true, navigationAvailable: true, targets: [])
        let record = RetainedSession(generation: host.generation, terminal: terminal)
        try await host.persist(record)
        let saved = try #require(try store.record(id: record.id))
        #expect(saved.terminal.openCodeNativeTabs == nil)
        #expect(saved.terminal.openCodeAttention == nil)
        #expect(!String(decoding: try JSONEncoder().encode(saved), as: UTF8.self).contains("synthetic-private-tab"))
        await host.shutdown()
    }
    @Test func everyRecordRemainsAfterRuntimeScreenEviction() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let local = LocalTerminalHost(), host = try PersistentTerminalHost(local: local, store: SessionStore(directory: dir))
        for _ in 0..<150 {
            _ = try await host.create(TerminalLaunchSpec(executable: "/usr/bin/true", workingDirectory: "/tmp", title: "fixture", harness: .shell))
            for _ in 0..<50 {
                if await local.sessions().allSatisfy({ !$0.process.isLive }) { break }
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        try await Task.sleep(for: .milliseconds(150))
        #expect(await local.sessions().count == 100)
        #expect(await host.sessions().count == 150)
        #expect(await host.sessions().allSatisfy { !$0.process.isLive })
        await host.shutdown()
    }
    @Test func endedRecordAndMetadataSurviveHostLoss() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        let local = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: URL(fileURLWithPath: "/private/tmp")))
        let host = try PersistentTerminalHost(local: local, store: store, generation: UUID())
        let terminal = try await host.create(TerminalLaunchSpec(executable: "/bin/sh", arguments: ["-c", "sleep 0.3"], workingDirectory: "/tmp", title: "fixture", harness: .shell))
        try await host.updateMetadata(terminal.id, metadata: SessionMetadata(customName: "Keep this", pinned: true))
        for _ in 0..<100 {
            if await host.sessions().first?.process.isLive == false { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        await host.shutdown()
        let nextLocal = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: URL(fileURLWithPath: "/private/tmp")))
        let next = try PersistentTerminalHost(local: nextLocal, store: SessionStore(directory: dir), generation: UUID())
        let record = try #require(await next.sessions().first)
        #expect(record.id == terminal.id)
        #expect(record.metadata?.customName == "Keep this")
        #expect(record.metadata?.pinned == true)
        #expect(!record.process.isLive)
        await next.shutdown()
    }
    @Test func quitTerminationRetainsRecordAndIdleStopRejectsLiveTask() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let local = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: URL(fileURLWithPath: "/private/tmp")))
        let host = try PersistentTerminalHost(local: local, store: SessionStore(directory: dir), generation: UUID())
        let created = try await host.create(TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp", title: "fixture", harness: .shell))
        await #expect(throws: (any Error).self) { try await host.stopIfIdle() }
        try await host.terminateForQuit([created.id])
        for _ in 0..<120 {
            if await host.sessions().first?.process.isLive == false { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let retained = try #require(await host.sessions().first)
        #expect(retained.retentionReason == .quit)
        #expect(retained.recordID == created.recordID)
        #expect(!retained.process.isLive)
        try await host.stopIfIdle()
    }
}
#endif
