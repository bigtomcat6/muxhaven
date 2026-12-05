#if canImport(Darwin)
import Foundation
import MuxHavenCore
import MuxHavenIngress
import Testing
@testable import MuxHavenHost

struct AgentMainRestoreTests {
    private final class BundleMarker: NSObject {}

    @Test(arguments: [true, false])
    func sameRecordClaudeResumeGrantsFreshCredentialOnlyAfterProof(provesResume: Bool) async throws {
        let base = URL(fileURLWithPath: "/private/tmp/MH-ar-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }

        let expected = HarnessSessionID("00000000-0000-4000-8000-000000000001")
        let fakeClaude = base.appendingPathComponent("claude")
        let script = provesResume ? """
            #!/bin/sh
            printf '%s' '{"session_id":"\(expected.rawValue)","transcript_path":"/tmp/\(expected.rawValue).jsonl","cwd":"/tmp","hook_event_name":"SessionStart","source":"resume"}' | "$MUXHAVEN_HOOK" --source claude-code
            exec /bin/sleep 20
            """ : "#!/bin/sh\nexit 1\n"
        try Data(script.utf8).write(to: fakeClaude)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeClaude.path)
        try Data("export PATH='\(base.path)':$PATH\n".utf8).write(to: base.appendingPathComponent(".zshenv"))

        let buildProducts = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent()
        let hook = buildProducts.appendingPathComponent("muxhaven-hook")
        try #require(FileManager.default.isExecutableFile(atPath: hook.path))
        let runtime = base.appendingPathComponent("runtime")
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let generation = UUID()
        let local = LocalTerminalHost(configuration: .init(hookExecutable: hook, runtimeBase: runtime),
            monitorSession: .shared, generation: generation, environment: ["HOME": base.path, "ZDOTDIR": base.path,
                "PATH": base.path + ":/usr/bin:/bin"])
        let store = try SessionStore(directory: base.appendingPathComponent("catalogue"), managed: true)
        let original = RetainedSession(generation: generation, terminal: TerminalSession(
            title: "Claude", workingDirectory: base.path, harness: .claudeCode, process: .interrupted,
            retentionReason: .interrupted, claudeCodeSession: ClaudeCodeSession(sessionID: expected,
                transcriptPath: "", title: "Recovered session", state: .ended)))
        let old = "test-previous-credential", fresh = "test-replacement-credential"
        let oldHash = try AgentOrchestrationRuntime.credentialHash(old)
        try store.save(original)
        let createID = UUID()
        _ = try store.beginAgentMain(operationID: createID, intent: "restore-test", credentialHash: oldHash,
                                     credentialRevision: 1, generation: generation, at: Date())
        _ = try store.settleAgentMain(operationID: createID, mainID: original.id, session: original,
                                     generation: generation, at: Date())
        let socket = base.appendingPathComponent("c")
        let helper = buildProducts.appendingPathComponent("muxhaven-agent")
        let host = try PersistentTerminalHost(local: local, store: store, generation: generation,
            agentLaunchAdapter: { spec, terminalID, launch in
                let launch = try #require(launch)
                #expect(launch == ClaudeAgentOrchestrationLaunch(credential: fresh, socket: socket,
                                                                 helperExecutable: helper))
                #expect(spec.startup?.resumeSessionID == expected && spec.startup?.firstPrompt == nil)
                #expect(try store.agentFamily(mainID: original.id)?.credentialHash == oldHash)
                return try await local.create(spec, id: terminalID, claudeOrchestration: launch)
            }, agentControlPerformer: { _, _, _, _ in }, agentSocketURL: socket,
            agentHelperExecutable: helper, agentCredentialGenerator: { fresh })
        do {
            if provesResume {
                let restored = try await host.recover(original.terminal.id, configuration: nil, operationID: UUID())
                #expect(restored.recordID == original.id && restored.id != original.terminal.id)
                #expect(try await host.agentCommand(.list, credential: fresh, operationID: UUID()) == .children([]))
                await #expect(throws: AgentOrchestrationError.invalidCredential) {
                    _ = try await host.agentCommand(.list, credential: old, operationID: UUID())
                }
            } else {
                await #expect(throws: TerminalHostError.self) {
                    _ = try await host.recover(original.terminal.id, configuration: nil, operationID: UUID())
                }
                #expect(try store.record(id: original.id) == original)
                #expect(try store.agentFamily(mainID: original.id)?.credentialHash == oldHash)
            }
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }
}
#endif
