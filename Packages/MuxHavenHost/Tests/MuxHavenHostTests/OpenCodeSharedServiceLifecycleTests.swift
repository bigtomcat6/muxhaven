#if canImport(Darwin)
import Foundation
import Testing
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

@Suite(.serialized, .timeLimit(.minutes(1)))
struct OpenCodeSharedServiceLifecycleTests {
    @Test func detachAndHostShutdownPreserveOwnershipBoundaries() async throws {
        let fixture = try OpenCodeServiceFixture.make()
        var env = fixture.environment; env.removeValue(forKey: "OPENCODE_CLI_CONFIG_CONTENT")
        env["PATH"] = fixture.root.path + ":/usr/bin:/bin"; env["FAKE_TUI_WAIT"] = "1"
        var root = URL(fileURLWithPath: #filePath); for _ in 0..<5 { root.deleteLastPathComponent() }
        let host = LocalTerminalHost(configuration: .init(hookExecutable: root.appendingPathComponent(".build/debug/muxhaven-hook"), runtimeBase: URL(fileURLWithPath: "/tmp")),
            monitorSession: .shared, environment: env, captureOpenCodeService: { [base = fixture.root] runtime, env, cwd in
                try .capture(runtime: runtime, environment: env, workingDirectory: cwd, until: .now + .seconds(2), systemDirectory: base.appendingPathComponent("system"), preferenceSources: [])
            })
        let unrelated = Process(); unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep"); unrelated.arguments = ["20"]
        unrelated.standardInput = FileHandle.nullDevice; unrelated.standardOutput = FileHandle.nullDevice; unrelated.standardError = FileHandle.nullDevice
        try unrelated.run()
        defer { if unrelated.isRunning { unrelated.terminate() }; unrelated.waitUntilExit() }
        do {
            var spec = TerminalLaunchSpec(executable: "/bin/zsh", workingDirectory: fixture.root.path, title: "fixture", harness: .opencode, startup: .init(harness: .opencode))
            spec.directHarnessStartup = true
            let a = try await host.create(spec), b = try await host.create(spec)
            let deadline = ContinuousClock.now + .seconds(10)
            while try fixture.events().filter({ $0.hasPrefix("tui-argv:") }).count < 2, .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(fixture.events().filter { $0.hasPrefix("tui-argv:") }.count == 2)
            let attachment = try await host.attach(a.id)
            await host.setFocus(attachment.id, focused: true)
            try await host.resize(a.id, columns: 100, rows: 35)
            await host.detach(attachment.id)
            #expect(await host.sessions().filter { $0.id == a.id || $0.id == b.id }.allSatisfy { $0.process.isLive })
            #expect(try !fixture.events().contains("eof"))
            await host.shutdown()
            #expect(try fixture.events().filter { $0 == "eof" }.count == 1)
            #expect(unrelated.isRunning)
        } catch { await host.shutdown(); throw error }
    }
}
#endif
