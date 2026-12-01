#if canImport(Darwin)
import Foundation
import Testing
import Synchronization
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

@Suite(.serialized, .timeLimit(.minutes(2)))
struct OpenCodeSharedLaunchTests {
    private func hook() -> URL {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return root.appendingPathComponent(".build/debug/muxhaven-hook")
    }
    private func wait(_ fixture: OpenCodeServiceFixture, count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while try fixture.events().filter({ $0.hasPrefix("tui-argv:") }).count < count, .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(fixture.events().filter { $0.hasPrefix("tui-argv:") }.count == count)
    }
    @Test(arguments: ["2.1.4", "2.2.0", "2.2.5", "2.2.7", "2.2.99", "2.3.0"], [false, true])
    func directAndIntegratedLaunchesShareSameRegistry(version: String, saved: Bool) async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "slow")
        var env = fixture.environment
        env.removeValue(forKey: "OPENCODE_CLI_CONFIG_CONTENT")
        env["PATH"] = fixture.root.path + ":/usr/bin:/bin"; env["ZDOTDIR"] = fixture.root.path
        env["FAKE_VERSION"] = version; env["FAKE_TUI_WAIT"] = "1"
        env["USER"] = "fixture"; env["LOGNAME"] = "fixture"
        env["LANG"] = "en_US.UTF-8"; env["LC_CTYPE"] = "UTF-8"; env["SHELL"] = "/bin/zsh"; env["PS1"] = ""
        // Reproduce worker startup files adding exports before the user profile.
        // Values are synthetic and remain inside this disposable HOME.
        try Data("export FIXTURE_WORKER_ONLY=synthetic-worker LC_ALL=C\n".utf8)
            .write(to: fixture.root.appendingPathComponent(".zshenv"))
        // Keep login shell PATH discovery deterministic inside the disposable HOME.
        try Data("export PATH=\(ZshIntegrationTestsQuote.quote(env["PATH"]!))\n".utf8).write(to: fixture.root.appendingPathComponent(".zprofile"))
        // The test compares equivalent service inputs, so restore the synthetic
        // exports after all worker startup files. Keep actual launch bindings
        // and terminal settings supplied by the Host, never fixture placeholders.
        let exports = env.filter { !$0.key.hasPrefix("MUXHAVEN_") }.sorted { $0.key < $1.key }
            .map { "export \($0.key)=\(ZshIntegrationTestsQuote.quote($0.value))" }.joined(separator: "\n")
        let login = #"""
        for fixture_name in ${(k)parameters[(R)*export*]}; do
          case "$fixture_name" in
            MUXHAVEN_*|TERM|COLORTERM) ;;
            *) typeset -g +x "$fixture_name" ;;
          esac
        done
        unset fixture_name
        """# + "\n" + exports + "\n"
        try Data(login.utf8).write(to: fixture.root.appendingPathComponent(".zlogin"))
        let config = fixture.root.appendingPathComponent("selected.json")
        try Data("{}".utf8).write(to: config)
        let serviceKeys = Mutex<[OpenCodeServiceKey]>([])
        let host = LocalTerminalHost(configuration: .init(hookExecutable: hook(), shellIntegration: true, runtimeBase: URL(fileURLWithPath: "/tmp")), monitorSession: .shared, environment: env, captureOpenCodeService: { [root = fixture.root] runtime, environment, directory in
            let snapshot = try OpenCodeServiceSnapshot.capture(runtime: runtime, environment: environment, workingDirectory: directory,
                until: .now + .seconds(2), systemDirectory: root.appendingPathComponent("system"), preferenceSources: [])
            serviceKeys.withLock { $0.append(snapshot.key) }
            return snapshot
        })
        do {
            #expect(await host.runtimeInfo()?.openCodeSharedServiceRevision == 1)
            #expect(await host.runtimeInfo()?.openCodeLaunchRevision == 7)
            var spec = TerminalLaunchSpec(executable: "/bin/zsh", arguments: ["-li"], workingDirectory: fixture.root.path,
                title: "controlled OpenCode", harness: .opencode, startup: .init(harness: .opencode),
                openCodeConfiguration: saved ? .init(name: "selected", path: config.path) : nil)
            spec.directHarnessStartup = true
            let first = try await host.create(spec)
            // Readiness is deliberately slow; status starts only after endpoint binding.
            #expect(first.openCodeResume == nil)
            #expect(first.activity == nil)
            spec.directHarnessStartup = false
            let second = try await host.create(spec)
            try await wait(fixture, count: 2)
            let keys = serviceKeys.withLock { $0 }
            try #require(keys.count == 2)
            // Report field names only: environment values and configuration
            // digests must not be expanded into Cloud failure logs.
            let differingEnvironmentKeys = Set(keys[0].environment.keys).union(keys[1].environment.keys)
                .filter { keys[0].environment[$0] != keys[1].environment[$0] }.sorted()
            #expect(differingEnvironmentKeys.isEmpty, "Shared launch environment differs at: \(differingEnvironmentKeys)")
            let sameExecutable = keys[0].executable == keys[1].executable
            let sameExecutableIdentity = keys[0].executableIdentity == keys[1].executableIdentity
            let sameVersion = keys[0].version == keys[1].version
            let sameSources = keys[0].sources == keys[1].sources
            #expect(sameExecutable)
            #expect(sameExecutableIdentity)
            #expect(sameVersion)
            #expect(sameSources)
            let events = try fixture.events()
            #expect(events.filter { $0 == "start" }.count == 1)
            #expect(!events.contains("marker-leak") && !events.contains("overlay-leak"))
            for line in events where line.hasPrefix("tui-argv:") {
                let argv = try JSONDecoder().decode([String].self, from: Data(line.dropFirst("tui-argv:".count).utf8))
                #expect(argv.first == "--server" && !argv.contains("--standalone"))
            }
            let records = try String(decoding: JSONEncoder().encode(await host.sessions()), as: UTF8.self)
            #expect(!records.contains("password") && !records.contains("leaseID") && !records.contains("127.0.0.1:"))
            try await host.terminateForQuit([first.id, second.id])
        } catch { await host.shutdown(); throw error }
        await host.shutdown()
        #expect(try fixture.events().filter { $0 == "eof" }.count == 1)
    }
}
private enum ZshIntegrationTestsQuote {
    static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
#endif
