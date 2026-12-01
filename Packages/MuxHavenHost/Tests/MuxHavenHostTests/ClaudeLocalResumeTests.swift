#if canImport(Darwin)
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenHost

struct ClaudeLocalResumeTests {
    private func root() throws -> URL {
        let url = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("MH-local-resume-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    private func host(at base: URL, bin: URL) throws -> LocalTerminalHost {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let hook = root.appendingPathComponent(".build/debug/muxhaven-hook")
        let home = base.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try Data("export PATH=\"\(bin.path):$PATH\"\n".utf8)
            .write(to: home.appendingPathComponent(".zshenv"))
        let runtime = base.appendingPathComponent("runtime")
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return LocalTerminalHost(configuration: HostConfiguration(hookExecutable: hook,
            runtimeBase: runtime),
            monitorSession: .shared,
            environment: ["HOME": home.path, "ZDOTDIR": home.path,
                          "PATH": bin.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
                          "PS1": "", "PS2": "", MuxHavenEnvironment.startup: ""])
    }

    private func spec(_ base: URL, sessionID: UUID) -> TerminalLaunchSpec {
        let directory = base.appendingPathComponent("work")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var spec = TerminalLaunchSpec(executable: "/bin/zsh", arguments: ["-l", "-i"],
            environment: [:], workingDirectory: directory.path, title: "Resume", harness: .claudeCode)
        spec.startup = HarnessStartup(harness: .claudeCode,
                                      resumeSessionID: HarnessSessionID(sessionID.uuidString.lowercased()))
        spec.claudeCodeSession = ClaudeCodeSession(
            sessionID: HarnessSessionID(sessionID.uuidString.lowercased()),
            transcriptPath: "", title: "", state: .idle)
        return spec
    }

    @Test func freshManagedResumeEvidenceIsRequiredAndObserved() async throws {
        let base = try root()
        defer { try? FileManager.default.removeItem(at: base) }
        let bin = base.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
        let sessionID = UUID()
        let executable = bin.appendingPathComponent("claude")
        try Data(#"""
        #!/bin/sh
        id=
        while [ $# -gt 0 ]; do
          case "$1" in --resume) id=$2; shift 2;; *) shift;; esac
        done
        printf '{"session_id":"%s","transcript_path":"/tmp/%s.jsonl","cwd":"/tmp","hook_event_name":"SessionStart","source":"resume"}' "$id" "$id" > "$TEST_START"
        "$MUXHAVEN_HOOK" --source claude-code < "$TEST_START"
        exec /bin/sleep 20
        """#.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let host = try host(at: base, bin: bin)
        var request = spec(base, sessionID: sessionID)
        request.environment["TEST_START"] = base.appendingPathComponent("start.json").path
        do {
            let session = try await host.create(request)
            defer { Task { try? await host.terminate(session.id) } }
            #expect(await host.awaitManagedClaudeResume(
                session.id, expected: HarnessSessionID(sessionID.uuidString.lowercased()),
                until: .now + .seconds(2)))
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }

    @Test func missingOrRejectedResumeIsNotAcceptedAsFreshEvidence() async throws {
        let base = try root()
        defer { try? FileManager.default.removeItem(at: base) }
        let bin = base.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
        let sessionID = UUID()
        let executable = bin.appendingPathComponent("claude")
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let host = try host(at: base, bin: bin)
        do {
            let session = try await host.create(spec(base, sessionID: sessionID))
            #expect(await host.awaitManagedClaudeResume(
                session.id, expected: HarnessSessionID(sessionID.uuidString.lowercased()),
                until: .now + .seconds(1)) == false)
            #expect(await host.sessions().first(where: { $0.id == session.id })?.process.isLive == false)
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }

    @Test(arguments: [false, true])
    func explicitClaudeRestoreKeepsTheRecordWhenResumeIsRejected(wrongSession: Bool) async throws {
        let base = try root()
        defer { try? FileManager.default.removeItem(at: base) }
        let bin = base.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
        let executable = bin.appendingPathComponent("claude")
        let script = wrongSession ? #"""
        #!/bin/sh
        id=00000000-0000-4000-8000-000000000002
        printf '{"session_id":"%s","transcript_path":"/tmp/%s.jsonl","cwd":"/tmp","hook_event_name":"SessionStart","source":"resume"}' "$id" "$id" | "$MUXHAVEN_HOOK" --source claude-code
        exec /bin/sleep 20
        """# : "#!/bin/sh\nexit 1\n"
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let local = try host(at: base, bin: bin)
        let store = try SessionStore(directory: base.appendingPathComponent("store"))
        let host = try PersistentTerminalHost(local: local, store: store)
        let retainedID = HarnessSessionID("00000000-0000-4000-8000-000000000001")
        let snapshot = ClaudeCodeSession(sessionID: retainedID, transcriptPath: "/tmp/\(retainedID.rawValue).jsonl",
                                         title: "Retained prompt", state: .ended)
        let original = RetainedSession(generation: host.generation,
            terminal: TerminalSession(title: "Claude", workingDirectory: "/tmp", harness: .claudeCode,
                process: .interrupted, retentionReason: .interrupted, claudeCodeSession: snapshot))
        try store.save(original)
        do {
            await #expect(throws: TerminalHostError.self) {
                _ = try await host.recover(original.terminal.id, configuration: nil, operationID: UUID())
            }
            #expect(try store.record(id: original.id) == original)
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }
}
#endif
