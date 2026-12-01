import Foundation
import MuxHavenCore
import MuxHavenIngress
import SwiftTerm
import Testing
@testable import MuxHavenHost

@Suite(.serialized)
struct LocalTerminalHostTests {
    @Test func sourceEndFactsIncludeSurfaceOrderedTabsAndSelectionButNotStatus() {
        let a = HarnessSessionID("ses_a"), b = HarnessSessionID("ses_b")
        var session = TerminalSession(title: "fixture", workingDirectory: "/fixture", harness: .opencode,
            surface: .conversation, openCodeConversationTabs: [a, b], openCodeConversationSelected: a)
        let original = HostSourceEndFacts(session)
        session.title = "renamed"
        #expect(HostSourceEndFacts(session) == original)
        session.openCodeConversationTabs = [b, a]
        #expect(HostSourceEndFacts(session) != original)
        session.openCodeConversationTabs = [a, b]
        session.openCodeConversationSelected = b
        #expect(HostSourceEndFacts(session) != original)
        session.openCodeConversationSelected = a
        session.surface = .tui
        #expect(HostSourceEndFacts(session) != original)
    }

    @Test func nativeSourceFactsTrackOrderAndRouteButNotTabActivity() {
        let a = HarnessSessionID("ses_a"), b = HarnessSessionID("ses_b")
        var session = TerminalSession(title: "fixture", workingDirectory: "/fixture", harness: .opencode)
        session.openCodeNativeTabs = .init(bridgeID: UUID(), reportSequence: 1,
            snapshot: .init(layoutGeneration: 1, enabled: true, route: .session(a),
                tabs: [.init(sessionID: a, title: "a", active: true, busy: false, attention: false),
                       .init(sessionID: b, title: "b", active: false, busy: false, attention: false)],
                canCreate: true, canReopen: false, complete: true),
            controlsAvailable: true, presentation: .native)
        let before = HostSourceEndFacts(session)
        session.openCodeNativeTabs?.snapshot.tabs[0].busy = true
        session.openCodeNativeTabs?.reportSequence = 2
        #expect(HostSourceEndFacts(session) == before)
        session.openCodeNativeTabs?.snapshot.tabs.reverse()
        #expect(HostSourceEndFacts(session) != before)
        session.openCodeNativeTabs?.snapshot.tabs.reverse()
        session.openCodeNativeTabs?.snapshot.route = .session(b)
        #expect(HostSourceEndFacts(session) != before)
    }

    #if canImport(Darwin)
    @Test func ptyContextPublicationDefersIngressFactsAndClosesInputAdmission() async throws {
        let routes = TerminalIngressRoutes()
        let terminal = try HostedTerminal(spec: .init(executable: "/bin/sh", arguments: ["-c", "exec /bin/sleep 30"],
            environment: ["ENV": "", "BASH_ENV": ""], workingDirectory: NSTemporaryDirectory(), title: "fixture", harness: .shell),
            routes: routes)
        let before = terminal.liveSourceEndState()
        let identity = HostSourceEndAdmission.Identity(operationID: UUID(), recordID: SessionRecordID(),
            terminalID: before.session.id, hostID: UUID(), generation: UUID(), contextRevision: 1)
        do {
            let permit = try terminal.beginContextPublication(identity, expectedStamp: before.stamp)
            routes.receive(.init(terminalID: before.session.id, source: .shellIntegration,
                payload: try JSONEncoder().encode(ShellIntegrationEvent.start(.claudeCode, port: nil))))
            let during = terminal.liveSourceEndState() // joins the already-enqueued ingress delivery
            #expect(HostSourceEndFacts(during.session) == HostSourceEndFacts(before.session))
            #expect(during.stamp == before.stamp)
            try permit.assertAdmitted()
            await #expect(throws: SourceEndAdmissionFailure.self) { try await terminal.sendInput([10]) }
            terminal.finishContextPublication(identity)
            let after = terminal.liveSourceEndState()
            #expect(after.stamp > before.stamp)
            #expect(after.session.recoveryHarness == .claudeCode)
            #expect(throws: SourceEndAdmissionFailure.self) { try permit.assertAdmitted() }
        } catch {
            terminal.finishContextPublication(identity)
            try terminal.terminate()
            try await eventually { terminal.liveSourceEndState().processEndObserved }
            throw error
        }
        try terminal.terminate()
        try await eventually { terminal.liveSourceEndState().processEndObserved }
    }

    private final class PanelLaunch {
        let base: URL
        let home: URL
        let host: LocalTerminalHost
        let shell: URL
        let integrated: Bool
        var id: TerminalSessionID?
        init(zsh: Bool, integration: Bool = true, monitorSession: URLSession = .shared) throws {
            integrated = zsh && integration
            base = try PrivateRuntimeDirectory.prepare(at: URL(fileURLWithPath: "/tmp/p8-" + UUID().uuidString.prefix(8)))
            home = try PrivateRuntimeDirectory.prepare(at: base.appendingPathComponent("home '雪"))
            shell = base.appendingPathComponent(zsh ? "zsh" : "sh")
            var root = URL(fileURLWithPath: #filePath)
            for _ in 0..<5 { root.deleteLastPathComponent() }
            host = LocalTerminalHost(configuration: HostConfiguration(hookExecutable: root.appendingPathComponent(".build/debug/muxhaven-hook"),
                shellIntegration: integration, runtimeBase: base), monitorSession: monitorSession)
            try Data(("#!/bin/sh\nroot=${0%/*}\n" + #"""
            if [ "$1" = -l ] && [ "$2" = -i ] && [ "$3" = -c ]; then
              printf '%s\n' lookup >> "$root/lookups"
              /bin/sleep "${TEST_LOOKUP_DELAY:-0}"
              # Model the PATH supplied by login initialization, then execute
              # the real probe instead of matching its private source text.
              PATH="$root:/usr/bin:/bin" /bin/sh -c "$4"
              exit $?
            fi
            """# + "\nexec /bin/" + (zsh ? "zsh" : "sh") + " \"$@\"\n").utf8).write(to: shell)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
            try ClaudeCodeFixtures.userSubmittedWork.write(to: base.appendingPathComponent("prompt.json"))
            let managedID = "00000000-0000-4000-8000-000000000001"
            let managedTranscript = "/tmp/\(managedID).jsonl"
            try Data(#"""
            {"session_id":"\#(managedID)","transcript_path":"\#(managedTranscript)","cwd":"/tmp","hook_event_name":"SessionStart","source":"startup"}
            """#.utf8).write(to: base.appendingPathComponent("managed-start.json"))
            try Data(#"""
            {"session_id":"\#(managedID)","transcript_path":"\#(managedTranscript)","cwd":"/tmp","hook_event_name":"UserPromptSubmit","prompt":"synthetic"}
            """#.utf8).write(to: base.appendingPathComponent("managed-prompt.json"))
            for name in ["claude", "codex", "opencode"] {
                let fake = base.appendingPathComponent(name)
                try Data(#"""
                #!/bin/sh
                if [ "${0##*/}" = opencode ] && [ "$1" = --version ]; then printf '1.19.4\n'; exit 0; fi
                printf '%s\0' "$@" > "$TEST_ROOT/args"
                # Publish the record through a visible empty state so a reader that only waits for
                # existence can be caught reading a partial record. TEST_ENV_GATE additionally
                # holds that empty state until the test releases it.
                : > "$TEST_ROOT/environment"
                if [ -n "${TEST_ENV_GATE:-}" ]; then
                  : > "$TEST_ENV_GATE.ready"
                  while [ ! -e "$TEST_ENV_GATE.release" ]; do /bin/sleep 0.01; done
                fi
                printf '%s\n' "$MUXHAVEN_TERMINAL_ID" "$MUXHAVEN_STATUS_SOCKET" "$MUXHAVEN_RUNTIME" "$MUXHAVEN_HOOK" "${MUXHAVEN_STARTUP-unset}" >> "$TEST_ROOT/environment"
                printf 'run\n' >> "$TEST_ROOT/runs"
                if [ "${0##*/}" = claude ]; then
                  "$MUXHAVEN_HOOK" --source claude-code < "$TEST_ROOT/managed-start.json"
                  "$MUXHAVEN_HOOK" --source claude-code < "$TEST_ROOT/managed-prompt.json"
                fi
                read gate
                exit 7
                """#.utf8).write(to: fake)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
            }
        }
        func request(_ kind: HarnessKind = .claudeCode) -> TerminalLaunchSpec {
            TerminalLaunchSpec(executable: shell.path, arguments: ["-l", "-i"],
                environment: ["HOME": home.path, "ZDOTDIR": home.path, "PATH": base.path + ":/usr/bin:/bin",
                    "TEST_ROOT": base.path, "PS1": "", "PS2": "", "ENV": "", "BASH_ENV": "",
                    "TMUX": "", "STY": "", "ZELLIJ": "", "CODEX_HOME": "", "MUXHAVEN_STARTUP": ""],
                workingDirectory: home.path, title: "Panel", harness: .shell, startup: HarnessStartup(harness: kind))
        }
        func close() async {
            if let id { try? await host.terminate(id) }
            let until = ContinuousClock.now + .seconds(5)
            while await host.sessions().contains(where: { $0.process.isLive }), ContinuousClock.now < until {
                try? await Task.sleep(for: .milliseconds(10))
            }
            await host.shutdown()
            try? FileManager.default.removeItem(at: base)
        }
    }

    @Test(arguments: [true, false])
    func claudeStartupIsDedicatedRegardlessOfShellIntegration(integration: Bool) async throws {
        try await checkPanelStartup(zsh: true, integration: integration)
    }

    @Test func claudeStartupWithoutZshIsAlsoDedicated() async throws {
        try await checkPanelStartup(zsh: false, integration: true)
    }

    @Test func directLaunchUsesResolvedExecutableWithShortPathAndReusesLookup() async throws {
        let f = try PanelLaunch(zsh: false)
        do {
            var request = f.request()
            request.environment["PATH"] = "/synthetic-short-path"
            for _ in 0..<2 {
                let session = try await f.host.create(request)
                f.id = session.id
                try await eventually { await f.host.sessions().first(where: { $0.id == session.id })?.activity?.status.agent == .working }
                try await f.host.sendInput([10], to: session.id)
                try await ended(f.host, session.id)
            }
            #expect(try String(contentsOf: f.base.appendingPathComponent("lookups"), encoding: .utf8) == "lookup\n")
            #expect(try String(contentsOf: f.base.appendingPathComponent("runs"), encoding: .utf8) == "run\nrun\n")
        } catch { await f.close(); throw error }
        await f.close()
    }

    @Test(arguments: [HarnessKind.codexCLI, .opencode])
    func startupOnZshUsesEachHarnessFunction(kind: HarnessKind) async throws {
        let f = try PanelLaunch(zsh: true, monitorSession: RouterEventProtocol.session)
        do {
            var request = f.request(kind)
            request.harness = kind
            request.startup?.firstPrompt = ""
            let session = try await f.host.create(request)
            f.id = session.id
            #expect(session.harness == kind)
            try await eventually { await f.host.sessions().first?.activity?.harness == kind }
            let env = try await environmentRecord(f)
            let args = try await argumentRecord(at: f.base, count: 4)
            try #require(args.count == 4)
            #expect(args[0] == (kind == .codexCLI ? "-c" : "--port"))
            if kind == .opencode {
                let port = try #require(Int(args[1]))
                try await eventually { !RouterEventProtocol.requests.requests(port).isEmpty }
            }
            #expect(env[4] == "unset")
            try await f.host.sendInput([10], to: session.id)
            try await eventually { await f.host.sessions().first?.activity?.ended == true }
            #expect(await f.host.sessions().first?.process == .running)
            #expect(await f.host.sessions().first?.activity?.status.agent != .completed)
            #expect(try String(contentsOf: f.base.appendingPathComponent("runs"), encoding: .utf8) == "run\n")
            try await f.host.sendInput(Array("exit\n".utf8), to: session.id)
            try await ended(f.host, session.id)
        } catch { await f.close(); throw error }
        await f.close()
    }

    @Test func directOpenCodeMonitorsTheGeneratedLoopbackPortAndStopsAtExit() async throws {
        let f = try PanelLaunch(zsh: false, monitorSession: RouterEventProtocol.session)
        do {
            let session = try await f.host.create(f.request(.opencode))
            f.id = session.id
            #expect(session.activity?.harness == .opencode)
            try await eventually { FileManager.default.fileExists(atPath: f.base.appendingPathComponent("args").path) }
            let args = try await argumentRecord(at: f.base, count: 4)
            try #require(args.count == 4)
            #expect(args[0] == "--port")
            #expect(Array(args.suffix(2)) == ["--hostname", "127.0.0.1"])
            let port = try #require(Int(args[1]))
            try await eventually { !RouterEventProtocol.requests.requests(port).isEmpty }
            #expect(RouterEventProtocol.requests.requests(port).allSatisfy { $0.host == "127.0.0.1" && $0.path == "/event" })
            try await f.host.sendInput([10], to: session.id)
            try await ended(f.host, session.id)
            try await eventually { RouterEventProtocol.requests.hasStopped(port) }
            #expect(await f.host.sessions().first?.activity?.ended == true)
            #expect(await f.host.sessions().first?.activity?.status.agent == session.activity?.status.agent)
        } catch { await f.close(); throw error }
        await f.close()
    }

    @Test func directCodexChainsOnlyTheReadOnlyFakeHomeNotify() async throws {
        let f = try PanelLaunch(zsh: false)
        do {
            let directory = f.home.appendingPathComponent(".codex")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let config = directory.appendingPathComponent("config.toml")
            let bytes = Data("notify = [\"synthetic user notify\", \"a'b\"]\n".utf8)
            try bytes.write(to: config)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
            var request = f.request(.codexCLI)
            request.harness = .codexCLI
            let session = try await f.host.create(request)
            f.id = session.id
            #expect(session.harness == .codexCLI)
            #expect(session.activity?.harness == .codexCLI)
            try await eventually { FileManager.default.fileExists(atPath: f.base.appendingPathComponent("environment").path) }
            let args = try await argumentRecord(at: f.base, count: 4)
            try #require(args.count == 4)
            #expect(args[0] == "-c")
            #expect(args[1].contains("codex-notify"))
            #expect(args[1].contains("synthetic user notify"))
            #expect(args[1].contains("a'b"))
            #expect(Array(args.suffix(2)) == ["-c", "tui.notifications=true"])
            #expect(try Data(contentsOf: config) == bytes)
            try await f.host.sendInput([10], to: session.id)
            try await ended(f.host, session.id)
            #expect(await f.host.sessions().first?.activity?.ended == true)
            #expect(await f.host.sessions().first?.activity?.status.agent != .completed)
            #expect(try Data(contentsOf: config) == bytes)
        } catch { await f.close(); throw error }
        await f.close()
    }

    @Test func concurrentPanelRequestsReserveCapacityDuringLookup() async throws {
        let f = try PanelLaunch(zsh: false)
        do {
            try FileManager.default.removeItem(at: f.base.appendingPathComponent("claude"))
            var request = f.request()
            request.environment["TEST_LOOKUP_DELAY"] = "0.5"
            let spec = request
            let host = f.host
            let refused = await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<(TerminalLimits.maxLiveTerminals + 8) {
                    group.addTask {
                        do { _ = try await host.create(spec); return false }
                        catch { return error as? TerminalHostError == .tooManyTerminals }
                    }
                }
                var count = 0
                for await value in group where value { count += 1 }
                return count
            }
            #expect(refused == 8)
            #expect(try String(contentsOf: f.base.appendingPathComponent("lookups"), encoding: .utf8) == "lookup\n")
            #expect(await f.host.sessions().isEmpty)
        } catch { await f.close(); throw error }
        await f.close()
    }

    @Test func integrationEnvironmentCannotBeSpoofedWhenDisabled() async throws {
        let f = try PanelLaunch(zsh: true, integration: false)
        do {
            var request = f.request()
            let runtime = try #require(FileManager.default.contentsOfDirectory(at: f.base, includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix("MuxHaven-") })
            request.environment["ZDOTDIR"] = runtime.appendingPathComponent("zsh").path
            var root = URL(fileURLWithPath: #filePath)
            for _ in 0..<5 { root.deleteLastPathComponent() }
            request.environment[MuxHavenEnvironment.hook] = root.appendingPathComponent(".build/debug/muxhaven-hook").path
            let session = try await f.host.create(request)
            f.id = session.id
            #expect(session.activity?.harness == .claudeCode)
            try await eventually { FileManager.default.fileExists(atPath: f.base.appendingPathComponent("runs").path) }
        } catch { await f.close(); throw error }
        await f.close()
    }

    @Test(arguments: [false, true])
    func shutdownOrCancellationDuringLookupCannotCreateTerminal(cancel: Bool) async throws {
        let f = try PanelLaunch(zsh: false)
        do {
            var request = f.request()
            request.environment["TEST_LOOKUP_DELAY"] = "0.5"
            let spec = request
            let host = f.host
            let launch = Task { try await host.create(spec) }
            try await eventually { FileManager.default.fileExists(atPath: f.base.appendingPathComponent("lookups").path) }
            if cancel { launch.cancel() } else { await f.host.shutdown() }
            do { _ = try await launch.value; Issue.record("Cancelled/stopped Host launched a terminal") }
            catch let error as TerminalHostError { guard case .launchFailed = error else { throw error } }
            #expect(await f.host.sessions().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: f.base.appendingPathComponent("runs").path))
        } catch { await f.close(); throw error }
        await f.close()
    }

    @Test(arguments: [false, true])
    func shutdownJoinsLookupChildrenFromReplacedLocators(replaceShell: Bool) async throws {
        let f = try PanelLaunch(zsh: false)
        let body = "#!/bin/sh\nprintf '%s' $$ > \"$TEST_ROOT/$LOOKUP_ID.pid\"\nwhile kill -0 $PPID 2>/dev/null; do :; done\n"
        try Data(body.utf8).write(to: f.shell)
        let alternate = f.base.appendingPathComponent("other-shell")
        try FileManager.default.copyItem(at: f.shell, to: alternate)
        var launches: [Task<TerminalSession, any Error>] = []
        do {
            for index in 0..<2 {
                var request = f.request()
                request.environment["LOOKUP_ID"] = "\(index)"
                if replaceShell && index == 1 { request.executable = alternate.path }
                let spec = request, host = f.host
                launches.append(Task { try await host.create(spec) })
                try await eventually { FileManager.default.fileExists(atPath: f.base.appendingPathComponent("\(index).pid").path) }
            }
            let start = ContinuousClock.now
            let host = f.host
            async let first: Void = host.shutdown()
            async let second: Void = host.shutdown()
            _ = await (first, second)
            #expect(ContinuousClock.now - start < .seconds(2))
            // Read only PIDs published by these owned children, before joining create's callers.
            for index in 0..<2 {
                let text = try String(contentsOf: f.base.appendingPathComponent("\(index).pid"), encoding: .utf8)
                let pid = try #require(Int32(text))
                var status: Int32 = 0
                #expect(waitpid(pid, &status, WNOHANG) == -1)
                #expect(errno == ECHILD)
            }
            #expect(await f.host.sessions().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: f.base.appendingPathComponent("runs").path))
        } catch {
            for task in launches { task.cancel(); _ = await task.result }
            await f.close(); throw error
        }
        for task in launches {
            task.cancel()
            if case .success = await task.result { Issue.record("Stopped Host created a terminal") }
        }
        await f.close()
    }

    @Test(arguments: ["missing", "notify", "override", "hook", "directory"])
    func panelLaunchFailuresLeaveNoRecordOrTerminalDirectory(reason: String) async throws {
        let f = try PanelLaunch(zsh: false)
        do {
            var request = f.request(reason == "notify" || reason == "override" ? .codexCLI : .claudeCode)
            switch reason {
            case "missing": try FileManager.default.removeItem(at: f.base.appendingPathComponent("claude"))
            case "notify":
                let directory = f.home.appendingPathComponent(".codex")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                try Data("notify = unsupported\n".utf8).write(to: directory.appendingPathComponent("config.toml"))
            case "override": request.environment["CODEX_HOME"] = f.home.path
            case "hook":
                // A separate Host has no configured hook; never remove the built helper.
                let host = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: f.base))
                do { _ = try await host.create(request); Issue.record("Missing hook accepted") }
                catch let error as TerminalHostError { guard case .launchFailed = error else { throw error } }
                #expect(await host.sessions().isEmpty)
                await host.shutdown()
                return await f.close()
            default: request.workingDirectory = f.base.appendingPathComponent("missing-directory").path
            }
            do { _ = try await f.host.create(request); Issue.record("Invalid launch accepted") }
            catch let error as TerminalHostError { guard case .launchFailed = error else { throw error } }
            #expect(await f.host.sessions().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: f.base.appendingPathComponent("runs").path))
            let runtime = try #require(FileManager.default.contentsOfDirectory(at: f.base, includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix("MuxHaven-") })
            #expect(try FileManager.default.contentsOfDirectory(atPath: runtime.path).sorted() == ["b", "g", "permission.sock", "s", "zsh"])
        } catch { await f.close(); throw error }
        await f.close()
    }

    /// A fake harness publishes its five-line launch environment record line by line from another
    /// process. File existence alone therefore does not mean the record is complete. `onPoll` runs
    /// before each readiness check so a test can observe that a reader is still waiting; it takes
    /// only the fixture base so callers may run the reader in another task.
    private func environmentRecord(at base: URL, lines: Int = 5,
                                   onPoll: (@Sendable () -> Void)? = nil) async throws -> [String] {
        let path = base.appendingPathComponent("environment")
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            onPoll?()
            if let text = try? String(contentsOf: path, encoding: .utf8) {
                let fields = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                // A complete record ends with a newline, which split reports as one empty field.
                if fields.count == lines + 1, fields[lines].isEmpty { return Array(fields.prefix(lines)) }
            }
            guard ContinuousClock.now < deadline else {
                Issue.record("Environment record at \(path.path) did not reach \(lines) complete lines")
                throw WaitError.timeout
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Test-side observation of the record reader: how often it polled and what it returned. The
    /// lock guards both fields; the reader task is the only writer of `returned`.
    private final class RecordProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var polls = 0
        private var returned: [String]?
        func polled() { lock.withLock { polls += 1 } }
        func record(_ value: [String]) { lock.withLock { returned = value } }
        var pollCount: Int { lock.withLock { polls } }
        var result: [String]? { lock.withLock { returned } }
    }

    @Test func environmentRecordReadinessRequiresEveryPublishedLine() async throws {
        let f = try PanelLaunch(zsh: false)
        let gate = f.base.appendingPathComponent("env-gate")
        let probe = RecordProbe()
        var reader: Task<[String], Error>?
        do {
            var request = f.request()
            request.environment["TEST_ENV_GATE"] = gate.path
            let session = try await f.host.create(request)
            f.id = session.id
            // The fake harness truncates the record, signals readiness and only then writes it.
            let ready = gate.appendingPathExtension("ready")
            let readyDeadline = ContinuousClock.now + .seconds(5)
            while !FileManager.default.fileExists(atPath: ready.path), ContinuousClock.now < readyDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(FileManager.default.fileExists(atPath: ready.path))
            let published = f.base.appendingPathComponent("environment")
            #expect(FileManager.default.fileExists(atPath: published.path))
            // Existence-only readiness would accept this publication as complete.
            #expect(try String(contentsOf: published, encoding: .utf8).isEmpty)
            // Read while the complete record is still gated. A reader that only waits for existence
            // returns the empty publication; a reader that requires every line keeps waiting.
            let base = f.base
            reader = Task {
                let env = try await environmentRecord(at: base, onPoll: { probe.polled() })
                probe.record(env)
                return env
            }
            let pollDeadline = ContinuousClock.now + .seconds(5)
            while probe.pollCount < 3, probe.result == nil, ContinuousClock.now < pollDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(probe.result == nil, "The reader returned while the record was still gated")
            #expect(probe.pollCount >= 3, "The reader stopped polling instead of waiting for the complete record")
            try Data().write(to: gate.appendingPathExtension("release"))
            let reader = try #require(reader)
            let env = try await reader.value
            // Guard the count before indexing so a short record is an expectation failure rather
            // than a fatal array crash; the original assertions stay exact.
            try #require(env.count == 5)
            #expect(env[0] == session.id.rawValue.uuidString)
            #expect(env[4] == "unset")
            try await f.host.sendInput([10], to: session.id)
            try await ended(f.host, session.id)
        } catch {
            // Never leave the reader running against a fixture that is about to be removed.
            reader?.cancel()
            _ = try? await reader?.value
            await f.close()
            throw error
        }
        await f.close()
    }

    private func argumentRecord(at base: URL, count: Int, onPoll: (@Sendable () -> Void)? = nil) async throws -> [String] {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            try Task.checkCancellation()
            onPoll?()
            if let text = try? String(contentsOf: base.appendingPathComponent("args"), encoding: .utf8) {
                let fields = text.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
                if fields.count == count + 1, fields.last == "" { return Array(fields.dropLast()) }
            }
            guard ContinuousClock.now < deadline else { throw WaitError.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func argumentRecordWaitsForEveryNulTerminatedArgument() async throws {
        let f = try PanelLaunch(zsh: false), probe = RecordProbe()
        let file = f.base.appendingPathComponent("args")
        try Data("--port\0".utf8).write(to: file)
        let base = f.base
        let reader = Task {
            let args = try await argumentRecord(at: base, count: 4, onPoll: { probe.polled() })
            probe.record(args); return args
        }
        do {
            let until = ContinuousClock.now + .seconds(5)
            while probe.pollCount < 3, probe.result == nil, ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(10)) }
            #expect(probe.result == nil, "A partial argument record was treated as launch readiness")
            try Data((["--port", "001234", "--hostname", "127.0.0.1"].joined(separator: "\0") + "\0").utf8).write(to: file)
            #expect(try await reader.value == ["--port", "001234", "--hostname", "127.0.0.1"])
        } catch { reader.cancel(); _ = await reader.result; await f.close(); throw error }
        await f.close()
    }

    private func environmentRecord(_ f: PanelLaunch, lines: Int = 5) async throws -> [String] {
        try await environmentRecord(at: f.base, lines: lines)
    }

    private func checkPanelStartup(zsh: Bool, integration: Bool) async throws {
        let f = try PanelLaunch(zsh: zsh, integration: integration)
        var step = "create"
        do {
            let session = try await f.host.create(f.request())
            f.id = session.id
            #expect(session.harness == .shell)
            // Claude is a dedicated MuxHaven launch even when shell integration
            // is available: its PTY program is `claude`, never a zsh handoff.
            #expect(session.activity?.harness == .claudeCode)
            try await eventually { await f.host.sessions().first?.activity?.status.agent == .working }
            #expect(await f.host.sessions().first?.activity?.ended == false)
            let args = try await argumentRecord(at: f.base, count: 4)
            #expect(args.count == 4)
            #expect(args[0] == "--settings")
            #expect(UUID(uuidString: args[3]) != nil)
            let settings = args[1]
            #expect(args[2] == "--session-id")
            #expect(try FileManager.default.attributesOfItem(atPath: settings)[.posixPermissions] as? Int == 0o600)
            let env = try await environmentRecord(f, lines: 5)
            #expect(env[0] == session.id.rawValue.uuidString)
            #expect(env[1].hasSuffix("/s"))
            #expect(env[2] == URL(fileURLWithPath: settings).deletingLastPathComponent().path)
            #expect(env[3].hasSuffix("/muxhaven-hook"))
            #expect(env[4] == "unset")
            step = "release harness"
            try await f.host.sendInput([10], to: session.id)
            try await ended(f.host, session.id)
            #expect(await f.host.sessions().first?.activity?.ended == true)
            #expect(try String(contentsOf: f.base.appendingPathComponent("runs"), encoding: .utf8) == "run\n")
            #expect(!FileManager.default.fileExists(atPath: settings))
        } catch {
            print("panel-startup diagnostic: zsh=\(zsh) integrated=\(integration) step=\(step) processes=\(await f.host.sessions().map(\.process)) error=\(error)")
            await f.close(); throw error
        }
        await f.close()
    }

    @Test(arguments: [HarnessKind.claudeCode, .codexCLI, .opencode], ["integrated", "direct-zsh", "direct-sh"])
    func verifiedFirstPromptPreservesArgvAndLaunchLifetime(kind: HarnessKind, mode: String) async throws {
        let literal = "  Synthetic 雪 e\u{301} 'quoted' \"double\"; $(touch \"$TEST_ROOT/injected\") `touch \"$TEST_ROOT/injected\"` \\ $HOME\nsecond line\n"
        // JSON overhead is 13/12/26 bytes; 49,152 JSON bytes encode to the existing 65,536-byte cap.
        let maximumASCII = kind == .claudeCode ? 49_139 : kind == .codexCLI ? 49_140 : 49_126
        for prompt: String? in [nil, "", literal, " \t\n", kind == .opencode ? "exec" : "review the synthetic changes",
                               String(repeating: "x", count: maximumASCII)] {
            let f = try PanelLaunch(zsh: mode != "direct-sh", integration: mode == "integrated", monitorSession: RouterEventProtocol.session)
            do {
                let configDirectory = f.home.appendingPathComponent(".codex")
                try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: false)
                let config = configDirectory.appendingPathComponent("config.toml")
                let configBytes = Data("notify = [\"synthetic notify\", \"a'b\"]\n".utf8)
                try configBytes.write(to: config)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
                var request = f.request(kind)
                request.startup?.firstPrompt = prompt
                let session = try await f.host.create(request)
                f.id = session.id
                let env = try await environmentRecord(f)
                var args = try String(contentsOf: f.base.appendingPathComponent("args"), encoding: .utf8)
                    .split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
                #expect(args.removeLast() == "")
                let extraCount = 4
                let suffix: [String] = prompt.flatMap { $0.isEmpty ? nil : $0 }.map { kind == .opencode ? ["--prompt", $0] : [$0] } ?? []
                try #require(args.count == extraCount + suffix.count)
                #expect(args.dropFirst(extraCount).map { Data($0.utf8) } == suffix.map { Data($0.utf8) })
                switch kind {
                case .claudeCode:
                    #expect(args[0] == "--settings")
                    #expect(try FileManager.default.attributesOfItem(atPath: args[1])[.posixPermissions] as? Int == 0o600)
                    #expect(args[2] == "--session-id")
                    #expect(UUID(uuidString: args[3]) != nil)
                    let settings = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args[1]))) as? [String: Any]
                    #expect(settings?["hooks"] != nil)
                case .codexCLI:
                    #expect(args[0] == "-c")
                    #expect(args[1].contains("codex-notify"))
                    #expect(args[1].contains("synthetic notify"))
                    #expect(args[1].contains("a'b"))
                    #expect(Array(args[2..<4]) == ["-c", "tui.notifications=true"])
                case .opencode:
                    #expect(args[0] == "--port")
                    #expect(Array(args[2..<4]) == ["--hostname", "127.0.0.1"])
                    let port = try #require(Int(args[1]))
                    try await eventually { !RouterEventProtocol.requests.requests(port).isEmpty }
                    #expect(RouterEventProtocol.requests.requests(port).allSatisfy { $0.host == "127.0.0.1" && $0.path == "/event" })
                case .shell: Issue.record("Not an agent harness")
                }
                #expect(env[0] == session.id.rawValue.uuidString)
                #expect(env[1].hasSuffix("/s"))
                #expect(env[2].contains(session.id.rawValue.uuidString))
                #expect(env[3].hasSuffix("/muxhaven-hook"))
                #expect(env[4] == "unset")
                // A dedicated Claude launch is not a zsh child even when the
                // request came through an integration-enabled shell profile.
                let shellHandoff = f.integrated && kind != .claudeCode
                try await f.host.sendInput([10], to: session.id)
                try await eventually { await f.host.sessions().first?.activity?.ended == true }
                if shellHandoff {
                    #expect(await f.host.sessions().first?.process == .running)
                    try await f.host.sendInput(Array("/bin/zsh -i -c 'print -r -- child > \"$TEST_ROOT/child\"'; print -r -- \"${MUXHAVEN_STARTUP-unset}\" > \"$TEST_ROOT/startup\"; exit\n".utf8), to: session.id)
                }
                try await ended(f.host, session.id)
                if shellHandoff {
                    #expect(try String(contentsOf: f.base.appendingPathComponent("child"), encoding: .utf8) == "child\n")
                    #expect(try String(contentsOf: f.base.appendingPathComponent("startup"), encoding: .utf8) == "unset\n")
                }
                #expect(try String(contentsOf: f.base.appendingPathComponent("runs"), encoding: .utf8) == "run\n")
                #expect(!FileManager.default.fileExists(atPath: f.base.appendingPathComponent("injected").path))
                #expect(try Data(contentsOf: config) == configBytes)
            } catch { await f.close(); throw error }
            await f.close()
        }
    }

    @Test(arguments: [HarnessKind.claudeCode, .codexCLI, .opencode], [true, false])
    func ambiguousOrUnsafeFirstPromptFailsBeforeAnySideEffect(kind: HarnessKind, zsh: Bool) async throws {
        let shell = try PanelLaunch(zsh: zsh)
        do {
            let commands: [String]
            switch kind {
            case .claudeCode: commands = "agents attach auth auto-mode doctor gateway import install logs mcp plugin plugins purge respawn rm setup-token stop kill ultrareview update upgrade help".split(separator: " ").map(String.init)
            case .codexCLI: commands = "agents exec e review login logout mcp plugin app-server remote-control app completion update doctor sandbox debug apply a resume queue archive delete migrate-rollouts unarchive fork cloud exec-server features help".split(separator: " ").map(String.init)
            default: commands = []
            }
            var cases: [(String, String)] = (commands + ["-p", " \t\n--help", "--", " -profile synthetic"])
                .map { (" \n" + $0 + "\t", "ambiguous") }
            cases.append((" \u{2003}-\u{301}synthetic", "ambiguous"))
            cases += [("bad\0prompt", "NUL"), (String(repeating: "x", count: 65_536), "limit"),
                   (String(repeating: "x", count: 50_000), "limit"),
                   (String(repeating: "x", count: kind == .claudeCode ? 49_140 : kind == .codexCLI ? 49_141 : 49_127), "limit"),
                   (String(repeating: "\n", count: 25_000), "limit"),
                   (String(repeating: "雪", count: 20_000), "limit")]
            for (prompt, problem) in cases {
                var request = shell.request(kind)
                request.startup?.firstPrompt = prompt
                do {
                    shell.id = try await shell.host.create(request).id
                    Issue.record("Ambiguous or unsafe first prompt was accepted")
                } catch let error as TerminalHostError {
                    guard case .launchFailed(let reason) = error else { throw error }
                    #expect(reason.contains("First prompt"))
                    #expect(reason.contains(problem))
                }
            }
            #expect(await shell.host.sessions().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: shell.base.appendingPathComponent("lookups").path))
            #expect(!FileManager.default.fileExists(atPath: shell.base.appendingPathComponent("runs").path))
            let runtime = try #require(FileManager.default.contentsOfDirectory(at: shell.base, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix("MuxHaven-") })
            #expect(try FileManager.default.contentsOfDirectory(atPath: runtime.path).sorted() == ["b", "g", "permission.sock", "s", "zsh"])
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    private final class StatusShell {
        let base: URL
        let home: URL
        let host: LocalTerminalHost
        let socket: URL
        var id: TerminalSessionID?

        init() throws {
            base = try PrivateRuntimeDirectory.prepare(at: URL(fileURLWithPath: "/tmp/s6-" + UUID().uuidString.prefix(8)))
            home = try PrivateRuntimeDirectory.prepare(at: base.appendingPathComponent("home"))
            var root = URL(fileURLWithPath: #filePath)
            for _ in 0..<5 { root.deleteLastPathComponent() }
            let hook = root.appendingPathComponent(".build/debug/muxhaven-hook")
            host = LocalTerminalHost(configuration: HostConfiguration(hookExecutable: hook,
                shellIntegration: true, runtimeBase: base))
            let runtime = try #require(FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix("MuxHaven-") })
            socket = runtime.appendingPathComponent("s")
            try ClaudeCodeFixtures.userSubmittedWork.write(to: base.appendingPathComponent("prompt.json"))
            try ClaudeCodeFixtures.turnSucceeded.write(to: base.appendingPathComponent("stop.json"))
            let fake = base.appendingPathComponent("claude")
            try Data(#"""
            #!/bin/sh
            printf 'run\n' >> "$TEST_ROOT/runs"
            "$MUXHAVEN_HOOK" --source claude-code < "$TEST_ROOT/prompt.json"
            read gate
            "$MUXHAVEN_HOOK" --source claude-code < "$TEST_ROOT/stop.json"
            read gate
            exit 7
            """#.utf8).write(to: fake)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        }

        func start() async throws -> TerminalSessionID {
            let session = try await host.create(TerminalLaunchSpec(executable: "/bin/zsh", arguments: ["-l", "-i"],
                environment: ["HOME": home.path, "ZDOTDIR": home.path, "PATH": base.path + ":/usr/bin:/bin",
                    "TEST_ROOT": base.path, "PS1": "", "PS2": "", "ENV": "", "BASH_ENV": "",
                    "TMUX": "", "STY": "", "ZELLIJ": "", "CODEX_HOME": "", "MUXHAVEN_STARTUP": "",
                    "XDG_CONFIG_HOME": home.appendingPathComponent(".config").path],
                workingDirectory: home.path, title: "Synthetic", harness: .shell))
            id = session.id
            return session.id
        }

        func send(_ payload: Data, from source: StatusSource, to id: TerminalSessionID) throws {
            try StatusIngressClient.send(StatusIngressMessage(terminalID: id, source: source, payload: payload),
                to: socket, timeout: .milliseconds(250))
        }

        func close() async {
            if let id { try? await host.terminate(id) }
            let deadline = ContinuousClock.now + .seconds(5)
            while await host.sessions().contains(where: { $0.process.isLive }), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            await host.shutdown()
            try? FileManager.default.removeItem(at: base)
        }
    }

    @Test func typedClaudeInANormalShellIsNeverAdopted() async throws {
        let shell = try StatusShell()
        do {
            let id = try await shell.start()
            let updates = await shell.host.sessionUpdates()
            _ = try await next(updates)
            // The shell integration does not wrap `claude`. The user's own
            // command runs, and its hooks cannot become MuxHaven status.
            try await shell.host.sendInput(Array("claude\n".utf8), to: id)
            try await eventually { FileManager.default.fileExists(atPath: shell.base.appendingPathComponent("runs").path) }
            #expect(await shell.host.sessions().first?.harness == .shell)
            #expect(await shell.host.sessions().first?.activity == nil)
            #expect(await shell.host.sessions().first?.harnessSessionID == nil)
            #expect(await shell.host.sessions().first?.claudeCodeSession == nil)
            // Release the user's foreground program twice; the shell survives.
            try await shell.host.sendInput([10], to: id)
            try await shell.host.sendInput([10], to: id)
            #expect(await shell.host.sessions().first?.activity == nil)
            #expect(await shell.host.sessions().first?.harnessSessionID == nil)
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func attentionSequenceAcrossResetsReachesCatalogue() async throws {
        let shell = try StatusShell()
        do {
            let id = try await shell.start()
            let updates = await shell.host.sessionUpdates()
            _ = try await next(updates)
            try shell.send(JSONEncoder().encode(ShellIntegrationEvent.start(.claudeCode, port: nil)), from: .shellIntegration, to: id)
            try await eventually { await shell.host.sessions().first?.activity?.status.attentionSequence == 0 }
            for sequence in [UInt64(1), 2] {
                try await shell.host.sendInput(Array("printf '\\033]9;Approval needed\\007'\n".utf8), to: id)
                try await eventually { await shell.host.sessions().first?.activity?.status.attentionSequence == sequence }
                var snapshot = try await next(updates)
                while snapshot?.first?.activity?.status.attentionSequence != sequence { snapshot = try await next(updates) }
                #expect(snapshot?.first?.id == id)
                #expect(snapshot?.first?.activity?.status.attention == "Approval needed")
                #expect(snapshot?.first?.activity?.status.agent == .idle)
                #expect(snapshot?.first?.activity?.status.since == nil)
            }
            try shell.send(JSONEncoder().encode(ShellIntegrationEvent.start(.codexCLI, port: nil)), from: .shellIntegration, to: id)
            try await eventually { await shell.host.sessions().first?.activity?.harness == .codexCLI }
            var snapshot = try await next(updates)
            while snapshot?.first?.activity?.harness != .codexCLI { snapshot = try await next(updates) }
            #expect(snapshot?.first?.activity?.status.attentionSequence == 2)
            #expect(snapshot?.first?.activity?.status.attention == nil)
            #expect(snapshot?.first?.harnessSessionID == nil)
            try await shell.host.sendInput(Array("printf '\\033]9;Approval needed\\007'\n".utf8), to: id)
            try await eventually { await shell.host.sessions().first?.activity?.status.attentionSequence == 3 }
            snapshot = try await next(updates)
            while snapshot?.first?.activity?.status.attentionSequence != 3 { snapshot = try await next(updates) }
            #expect(snapshot?.first?.id == id)
            #expect(snapshot?.first?.activity?.status.attention == "Approval needed")
            try shell.send(JSONEncoder().encode(ShellIntegrationEvent.end(.codexCLI, exitStatus: 0)), from: .shellIntegration, to: id)
            try await eventually { await shell.host.sessions().first?.activity?.ended == true }
            try await shell.host.sendInput(Array("true\n".utf8), to: id)
            try await eventually { await shell.host.sessions().first?.activity == nil }
            try shell.send(JSONEncoder().encode(ShellIntegrationEvent.start(.claudeCode, port: nil)), from: .shellIntegration, to: id)
            try await eventually { await shell.host.sessions().first?.activity?.harness == .claudeCode }
            snapshot = try await next(updates)
            while snapshot?.first?.activity?.harness != .claudeCode { snapshot = try await next(updates) }
            #expect(snapshot?.first?.activity?.status.attentionSequence == 3)
            #expect(snapshot?.first?.activity?.status.attention == nil)
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func unknownTerminalIsDropped() async throws {
        let shell = try StatusShell()
        do {
            _ = try await shell.start()
            let unknown = TerminalSessionID()
            try shell.send(JSONEncoder().encode(ShellIntegrationEvent.start(.claudeCode, port: nil)), from: .shellIntegration, to: unknown)
            try shell.send(ClaudeCodeFixtures.userSubmittedWork, from: .claudeCode, to: unknown)
            try await Task.sleep(for: .milliseconds(100))
            #expect(await shell.host.sessions().count == 1)
            #expect(await shell.host.sessions().first?.activity == nil)
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func programAttentionAndRawTextNeverChangeAgentStatus() async throws {
        let shell = try StatusShell()
        do {
            let id = try await shell.start()
            try shell.send(JSONEncoder().encode(ShellIntegrationEvent.start(.claudeCode, port: nil)), from: .shellIntegration, to: id)
            try await eventually { await shell.host.sessions().first?.activity != nil }
            try shell.send(ClaudeCodeFixtures.userSubmittedWork, from: .claudeCode, to: id)
            try await eventually { await shell.host.sessions().first?.activity?.status.agent == .working }
            for (command, attention) in [
                ("printf '\\007'", ""),
                ("printf '\\033]777;notify;Title;Body\\007'", "Title: Body"),
                ("printf '\\033]9;safe\\342\\200\\256" + String(repeating: "x", count: 250) + "\\007'", "safe" + String(repeating: "x", count: 196))] {
                try await shell.host.sendInput(Array((command + "\n").utf8), to: id)
                try await eventually { await shell.host.sessions().first?.activity?.status.attention == attention }
                #expect(await shell.host.sessions().first?.activity?.status.agent == .working)
            }
            try shell.send(CodexFixtures.turnSucceeded, from: .codex, to: id)
            try shell.send(ClaudeCodeFixtures.turnSucceeded, from: .terminal, to: id)
            try await shell.host.sendInput(Array("print -r -- 'completed failed cancelled'; print -r -- ready > \"$TEST_ROOT/raw-done\"\n".utf8), to: id)
            try await eventually { FileManager.default.fileExists(atPath: shell.base.appendingPathComponent("raw-done").path) }
            #expect(await shell.host.sessions().first?.activity?.status.agent == .working)
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test(arguments: [Duration.zero, .milliseconds(80)])
    func statusEventsStayOrderedAndCatalogueCoalesces(consumerDelay: Duration) async throws {
        let shell = try StatusShell()
        do {
            let id = try await shell.start()
            // Publication is rate-limited from registration/emission, not from when
            // the consumer resumes. Anchor before registration so delivery delay
            // cannot shorten the interval measured by the test.
            let began = ContinuousClock.now
            let updates = await shell.host.sessionUpdates()
            _ = try await next(updates)
            // Finish the status transition before the first publication boundary. The
            // delay belongs to the consumer: a publication emitted before a later
            // catalogue transition is still a valid coalesced snapshot, so shifting
            // the transition itself into that window would make this assertion racy.
            try shell.send(JSONEncoder().encode(ShellIntegrationEvent.start(.claudeCode, port: nil)), from: .shellIntegration, to: id)
            try await eventually { await shell.host.sessions().first?.activity != nil }
            try shell.send(ClaudeCodeFixtures.userSubmittedWork, from: .claudeCode, to: id)
            try await eventually { await shell.host.sessions().first?.activity?.status.agent == .working }
            try shell.send(ClaudeCodeFixtures.inputRequested, from: .claudeCode, to: id)
            try await eventually { await shell.host.sessions().first?.activity?.status.agent == .waitingForInput }
            try await Task.sleep(for: consumerDelay)
            let waiting = try #require(try await next(updates)?.first)
            #expect(ContinuousClock.now - began >= .milliseconds(250))
            #expect(waiting.activity?.status.agent == .waitingForInput)

            // A fresh subscriber gives this phase a known publication origin;
            // dequeuing the previous update does not reveal its emission time.
            let staleBegan = ContinuousClock.now
            let staleUpdates = await shell.host.sessionUpdates()
            _ = try await next(staleUpdates)
            try await shell.host.sendInput([65], to: id)
            try await eventually { await shell.host.sessions().first?.activity?.status.isStale == true }
            try await Task.sleep(for: consumerDelay)
            // Observe the original subscriber first: its second publication must
            // also respect the interval, independently of the fresh subscriber.
            let originalStale = try #require(try await next(updates)?.first)
            #expect(ContinuousClock.now - began >= .milliseconds(500))
            #expect(originalStale.activity?.status.agent == .waitingForInput)
            #expect(originalStale.activity?.status.isStale == true)
            let stale = try #require(try await next(staleUpdates)?.first)
            #expect(ContinuousClock.now - staleBegan >= .milliseconds(250))
            #expect(stale.activity?.status.agent == .waitingForInput)
            #expect(stale.activity?.status.isStale == true)
            #expect(originalStale.activity?.status == stale.activity?.status)
            try await shell.host.terminate(id)
            try await ended(shell.host, id)
            let final = await shell.host.sessions().first
            #expect(final?.activity?.ended == true)
            try shell.send(JSONEncoder().encode(ShellIntegrationEvent.start(.codexCLI, port: nil)), from: .shellIntegration, to: id)
            try await Task.sleep(for: .milliseconds(50))
            #expect(await shell.host.sessions().first == final)
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test(arguments: [false, true])
    func terminalExitEndsBackgroundOrSuspendedHarness(suspended: Bool) async throws {
        let shell = try StatusShell()
        do {
            let id = try await shell.start()
            try shell.send(JSONEncoder().encode(ShellIntegrationEvent.start(.claudeCode, port: nil)), from: .shellIntegration, to: id)
            try await eventually { await shell.host.sessions().first?.activity != nil }
            try shell.send(ClaudeCodeFixtures.userSubmittedWork, from: .claudeCode, to: id)
            try await eventually { await shell.host.sessions().first?.activity?.status.agent == .working }
            let stop = suspended ? "kill -STOP $!; " : ""
            try await shell.host.sendInput(Array("sleep 30 & \(stop)print -r -- ready > \"$TEST_ROOT/job\"\n".utf8), to: id)
            try await eventually { FileManager.default.fileExists(atPath: shell.base.appendingPathComponent("job").path) }
            try await shell.host.terminate(id)
            try await ended(shell.host, id)
            #expect(await shell.host.sessions().first?.activity?.ended == true)
            #expect(await shell.host.sessions().first?.activity?.status.agent == .working)
        } catch { await shell.close(); throw error }
        await shell.close()
    }
    #endif

    private func spec(_ command: String) -> TerminalLaunchSpec {
        TerminalLaunchSpec(executable: "/bin/sh", arguments: ["-c", command],
                           workingDirectory: "/tmp", title: "Test", harness: .shell)
    }

    private func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while try await !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Condition not met within five seconds")
                throw WaitError.timeout
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private enum WaitError: Error { case timeout }

    private func next<T: Sendable>(_ stream: AsyncStream<T>, timeout: Duration = .seconds(5)) async throws -> T? {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                return await iterator.next()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw WaitError.timeout
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func ended(_ host: LocalTerminalHost, _ id: TerminalSessionID) async throws {
        try await eventually { await host.sessions().contains { $0.id == id && !$0.process.isLive } }
    }

    private func cleanup(_ host: LocalTerminalHost) async {
        for session in await host.sessions() where session.process.isLive {
            try? await host.terminate(session.id)
        }
    }

    private func withHost(_ body: (LocalTerminalHost) async throws -> Void) async throws {
        let host = LocalTerminalHost()
        do { try await body(host) } catch { await cleanup(host); throw error }
        await cleanup(host)
    }

    private func replica(_ attachment: TerminalAttachment, columns: Int = 80, rows: Int = 24) async throws -> ReplicaTerminal {
        let first = try #require(try await next(attachment.updates))
        guard case .bytes(let bytes) = first else {
            Issue.record("First attachment update must be a full presentation")
            throw WaitError.timeout
        }
        let replica = ReplicaTerminal(columns: columns, rows: rows)
        replica.feed(bytes)
        return replica
    }

    @Test func createRunsCommandAndRecordsExit() async throws {
        try await withHost { host in
            let session = try await host.create(spec("printf hello; exit 3"))
            #expect(session.process == .running || session.process == .starting)
            try await ended(host, session.id)
            #expect(await host.sessions().first?.process == .exited(code: 3))
            let replica = try await replica(host.attach(session.id))
            #expect(replica.terminal.getLine(row: 0)?.translateToString(trimRight: true) == "hello")
            #expect(replica.emitted.isEmpty)
        }
    }

    @Test func appearanceAppliesToLiveAndLaterButNotEndedScreens() async throws {
        try await withHost { host in
            let first = AppearanceFixture.first
            let second = AppearanceFixture.second
            await host.setAppearance(first)
            // The child queries immediately, before any attachment or later Host call.
            let query = try await host.create(spec("stty raw -echo; printf '\\033]11;?\\007'; reply=$(dd bs=1 count=25 2>/dev/null); printf '%s' \"$reply\" | od -An -tx1"))
            try await ended(host, query.id)
            let queryText = try await host.preview(query.id, lines: 10).joined(separator: " ")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            #expect(queryText == "1b 5d 31 31 3b 72 67 62 3a 32 33 32 33 2f 34 35 34 35 2f 36 37 36 37 1b 5c")

            let live = try await host.create(spec("printf '\\033]2;appearance-ready\\007'; read gate"))
            try await eventually { await host.sessions().contains { $0.id == live.id && $0.title == "appearance-ready" } }
            let attachment = try await host.attach(live.id)
            let display = try await replica(attachment)
            #expect(display.terminal.foregroundColor == Color(red: 0x1212, green: 0x3434, blue: 0x5656))
            #expect(display.terminal.backgroundColor == Color(red: 0x2323, green: 0x4545, blue: 0x6767))
            await host.setAppearance(second)
            let update = try #require(try await next(attachment.updates))
            guard case .bytes(let bytes) = update else { Issue.record("Expected appearance presentation"); return }
            display.feed(bytes)
            #expect(display.terminal.foregroundColor == Color(red: 0xabab, green: 0xcdcd, blue: 0xefef))
            #expect(display.terminal.backgroundColor == Color(red: 0x9898, green: 0x7676, blue: 0x5454))
            #expect(display.terminal.cursorColor == Color(red: 0x8787, green: 0x6565, blue: 0x4343))
            #expect(display.emitted.isEmpty)
            let endedDisplay = try await replica(host.attach(query.id))
            #expect(endedDisplay.terminal.backgroundColor == Color(red: 0x2323, green: 0x4545, blue: 0x6767))
            let later = try await host.create(spec("exit 0"))
            try await ended(host, later.id)
            let laterDisplay = try await replica(host.attach(later.id))
            #expect(laterDisplay.terminal.backgroundColor == Color(red: 0x9898, green: 0x7676, blue: 0x5454))
            await host.detach(attachment.id)
        }
    }

    @Test func identicalHostAppearancePreservesProgramColorsOnReactivation() async throws {
        try await withHost { host in
            await host.setAppearance(AppearanceFixture.first)
            let session = try await host.create(spec("printf '\\033]10;#abcdef;#fedcba;#010203\\007\\033]4;1;#040506;200;#070809\\007\\033]2;program-colors-ready\\007'; read gate"))
            try await eventually { await host.sessions().first?.title == "program-colors-ready" }
            await host.setAppearance(AppearanceFixture.first)
            let display = try await replica(host.attach(session.id))
            let render = display.terminal.makeRenderSnapshot(scope: .full)
            #expect(render.foregroundColor == Color(red: 0xabab, green: 0xcdcd, blue: 0xefef))
            #expect(render.backgroundColor == Color(red: 0xfefe, green: 0xdcdc, blue: 0xbaba))
            #expect(render.cursorColor == Color(red: 0x0101, green: 0x0202, blue: 0x0303))
            #expect(render.palette[1] == Color(red: 0x0404, green: 0x0505, blue: 0x0606))
            #expect(render.palette[200] == Color(red: 0x0707, green: 0x0808, blue: 0x0909))
            #expect(display.emitted.isEmpty)
        }
    }

    @Test func launchFailureCreatesNoRecord() async throws {
        let host = LocalTerminalHost()
        var invalid = spec("exit 0")
        invalid.executable = "/nonexistent/muxhaven"
        do { _ = try await host.create(invalid); Issue.record("Launch should fail") }
        catch TerminalHostError.launchFailed { }
        #expect(await host.sessions().isEmpty)
        invalid = spec("exit 0")
        invalid.workingDirectory = "/nonexistent/muxhaven"
        do { _ = try await host.create(invalid); Issue.record("Invalid cwd should fail") }
        catch TerminalHostError.launchFailed { }
        #expect(await host.sessions().isEmpty)
    }

    @Test func inputReachesChild() async throws {
        try await withHost { host in
            var launch = spec("")
            launch.executable = "/bin/cat"; launch.arguments = []
            let session = try await host.create(launch)
            let attachment = try await host.attach(session.id)
            let consumer = Task {
                var frames: [[UInt8]] = []
                for await update in attachment.updates {
                    if case .bytes(let bytes) = update { frames.append(bytes) }
                }
                return frames
            }
            try await host.sendInput(Array("abc\r".utf8), to: session.id)
            try await eventually { try await host.preview(session.id, lines: 3).filter { $0 == "abc" }.count == 2 }
            try await Task.sleep(for: .milliseconds(80))
            await host.detach(attachment.id)
            let result = ReplicaTerminal(columns: 80, rows: 24)
            for bytes in await consumer.value { result.feed(bytes) }
            #expect(result.terminal.getLine(row: 0)?.translateToString(trimRight: true) == "abc")
            #expect(result.terminal.getLine(row: 1)?.translateToString(trimRight: true) == "abc")
            #expect(result.emitted.isEmpty)
        }
    }

    @Test func detachDoesNotStopProcess() async throws {
        try await withHost { host in
            let session = try await host.create(spec("trap '' HUP; trap 'sleep 0.2; exit 0' TERM; printf '\\033]2;ready\\007'; read gate"))
            try await eventually { await host.sessions().first?.title == "ready" }
            let one = try await host.attach(session.id)
            let two = try await host.attach(session.id)
            _ = try await next(two.updates)
            await host.detach(one.id)
            var iterator = one.updates.makeAsyncIterator()
            _ = await iterator.next()
            #expect(await iterator.next() == nil)
            try await Task.sleep(for: .milliseconds(200))
            #expect(await host.sessions().first?.process == .running)
            try await host.terminate(session.id)
            // Consume each process transition; a stalled bounded stream is intentionally lossy.
            var otherEvents = [try #require(try await next(two.updates)),
                               try #require(try await next(two.updates))]
            while !otherEvents.contains(.process(.exited(code: 0))) {
                otherEvents.append(try #require(try await next(two.updates)))
            }
            #expect(otherEvents.contains(.process(.terminating)))
            #expect(otherEvents.contains(.process(.exited(code: 0))))
            try await ended(host, session.id)
            #expect(await host.sessions().first?.process == .exited(code: 0))
            await host.detach(two.id)
        }
    }

    @Test func terminalsWithSameHarnessSessionStayDistinct() async throws {
        try await withHost { host in
            var launch = spec("exit 0")
            launch.harness = .opencode // Metadata only; both commands are /bin/sh, never a real harness.
            launch.title = "A"
            let one = try await host.create(launch)
            launch.title = "B"
            let two = try await host.create(launch)
            try await ended(host, one.id); try await ended(host, two.id)
            // Exercise the catalogue's production snapshot receiver, not a new public binding API.
            var first = try #require(await host.sessions().first { $0.id == one.id })
            var second = try #require(await host.sessions().first { $0.id == two.id })
            first.harnessSessionID = HarnessSessionID("ses_123")
            second.harnessSessionID = first.harnessSessionID
            await host.received(first); await host.received(second)
            let all = await host.sessions()
            #expect(all.count == 2)
            #expect(Set(all.map(\.id)) == Set([first.id, second.id]))
            #expect(all.allSatisfy { $0.harnessSessionID == HarnessSessionID("ses_123") })
            #expect(all.contains(first) && all.contains(second))
            try await host.forget(first.id)
            #expect(await host.sessions() == [second])
            await #expect(throws: TerminalHostError.unknownTerminal) { try await host.forget(first.id) }
        }
    }

    @Test func resizeRejectsZero() async throws {
        try await withHost { host in
            let session = try await host.create(spec("exec sleep 30"))
            for (columns, rows) in [(0, 0), (1, 24), (80, 1), (513, 24), (80, 257)] {
                await #expect(throws: TerminalHostError.invalidSize) {
                    try await host.resize(session.id, columns: columns, rows: rows)
                }
            }
            let replica = try await replica(host.attach(session.id))
            let expected = try CanonicalScreen(columns: 80, rows: 24)
            expectConverged(expected, replica, historyLines: 0)
            var bad = spec("exit 0"); bad.columns = 0
            await #expect(throws: TerminalHostError.invalidSize) { _ = try await host.create(bad) }
            #expect(await host.sessions().count == 1)
        }
    }

    @Test func resizeUpdatesPTYAndInvalidatesAttachments() async throws {
        try await withHost { host in
            let session = try await host.create(spec("read line; stty size"))
            let attachment = try await host.attach(session.id)
            var iterator = attachment.updates.makeAsyncIterator()
            _ = await iterator.next()
            try await host.resize(session.id, columns: 91, rows: 47)
            try await host.sendInput([13], to: session.id)
            try await ended(host, session.id)
            try await Task.sleep(for: .milliseconds(80))
            await host.detach(attachment.id)
            let replica = ReplicaTerminal(columns: 91, rows: 47)
            while let update = await iterator.next() {
                if case .bytes(let bytes) = update { replica.feed(bytes) }
            }
            #expect(try await host.preview(session.id, lines: 10).contains("47 91"))
            #expect(replica.terminal.contentSnapshot(region: .viewport).rows.contains { $0.text.contains("47 91") })
        }
    }

    @Test func inputAfterExitIsRejected() async throws {
        let host = LocalTerminalHost()
        let session = try await host.create(spec("exec /usr/bin/true"))
        try await ended(host, session.id)
        await #expect(throws: TerminalHostError.notRunning) { try await host.sendInput([65], to: session.id) }
        let before = await host.sessions()
        try await host.terminate(session.id)
        #expect(await host.sessions() == before)
    }

    @Test func forgetLiveTerminalIsRejected() async throws {
        try await withHost { host in
            let session = try await host.create(spec("exec sleep 30"))
            await #expect(throws: TerminalHostError.stillRunning) { try await host.forget(session.id) }
            try await host.terminate(session.id)
            await #expect(throws: TerminalHostError.notRunning) { try await host.sendInput([65], to: session.id) }
            try await ended(host, session.id)
        }
    }

    @Test func endedRecordsAreBounded() async throws {
        let host = LocalTerminalHost()
        var first: TerminalSessionID?
        for index in 0..<101 {
            let session = try await host.create(spec("exec /usr/bin/true"))
            #expect(session.process == .starting || session.process == .running)
            if index == 0 { first = session.id }
            try await ended(host, session.id)
        }
        #expect(await host.sessions().count == 100)
        #expect(await !host.sessions().contains { $0.id == first })
    }

    @Test func liveTerminalLimit() async throws {
        try await withHost { host in
            var ids: [TerminalSessionID] = []
            for _ in 0..<32 { ids.append(try await host.create(spec("exec sleep 30")).id) }
            await #expect(throws: TerminalHostError.tooManyTerminals) { _ = try await host.create(spec("exec sleep 30")) }
            try await host.terminate(ids[0]); try await ended(host, ids[0])
            _ = try await host.create(spec("exec /usr/bin/true"))
            #expect(await host.sessions().filter { $0.process.isLive }.count <= 32)
        }
    }

    @Test func firstCreatedButLastEndedSurvivesRetentionLimit() async throws {
        try await withHost { host in
            let first = try await host.create(spec("read gate; exit 3"))
            var oldestEnded: TerminalSessionID?
            for index in 0..<100 {
                let session = try await host.create(spec("exec /usr/bin/true"))
                if index == 0 { oldestEnded = session.id }
                try await ended(host, session.id)
            }
            #expect(await host.sessions().count == 101) // Live records never consume ended retention.
            try await host.sendInput([13], to: first.id)
            try await eventually { await host.sessions().allSatisfy { !$0.process.isLive } }
            let records = await host.sessions()
            #expect(records.count == 100)
            #expect(records.first { $0.id == first.id }?.process == .exited(code: 3))
            #expect(!records.contains { $0.id == oldestEnded })
        }
    }

    @Test func equalEndTimesEvictOldestCreationFirst() async throws {
        let host = LocalTerminalHost()
        var ids: [TerminalSessionID] = []
        for index in 0..<100 {
            let session = try await host.create(spec("exec /usr/bin/true"))
            try await ended(host, session.id)
            ids.append(session.id)
            // Controlled snapshots exercise the real receiver without relying on wall-clock ties.
            // The second inserted record has the earlier creation time of the tied pair.
            let created = index == 0 ? 20 : (index == 1 ? 10 : 30 + index)
            await host.received(TerminalSession(id: session.id, title: session.title,
                workingDirectory: session.workingDirectory, harness: session.harness,
                process: .exited(code: 0), createdAt: Date(timeIntervalSince1970: Double(created)),
                lastActivityAt: Date(timeIntervalSince1970: index < 2 ? 100 : 200)))
        }
        let newest = try await host.create(spec("exec /usr/bin/true"))
        try await ended(host, newest.id)
        let records = await host.sessions()
        #expect(records.count == 100)
        #expect(records.contains { $0.id == ids[0] })
        #expect(!records.contains { $0.id == ids[1] })
        #expect(records.contains { $0.id == newest.id })
    }

    @Test func slowConsumerConverges() async throws {
        let host = LocalTerminalHost()
        let session = try await host.create(spec("seq 1 20000"))
        let attachment = try await host.attach(session.id)
        try await ended(host, session.id)
        try await Task.sleep(for: .milliseconds(80))
        await host.detach(attachment.id)
        let replica = ReplicaTerminal(columns: 80, rows: 24)
        for await update in attachment.updates {
            if case .bytes(let bytes) = update { replica.feed(bytes) }
        }
        let expected = try CanonicalScreen(columns: 80, rows: 24)
        expected.feed(Array((1...20_000).map { "\($0)\r\n" }.joined().utf8))
        expectConverged(expected, replica, historyLines: 2_000)
    }

    @Test func boundedLagRecoveryLeavesLatestResyncWithoutLoop() async throws {
        try await withHost { host in
            let session = try await host.create(spec("stty -echo; printf '\\033]2;ready\\007'; while read line; do printf '%s\\r\\n' \"$line\"; done"))
            try await eventually { await host.sessions().first?.title == "ready" }
            let attachment = try await host.attach(session.id)
            // A paced producer guarantees >64 distinct encode ticks, unlike a single seq burst.
            for index in 1...75 {
                try await host.sendInput(Array("\(index)\n".utf8), to: session.id)
                try await Task.sleep(for: .milliseconds(30))
            }
            try await eventually { try await host.preview(session.id, lines: 1) == ["75"] }
            try await Task.sleep(for: .milliseconds(100))
            var updates: [PresentationUpdate] = []
            updates.append(try #require(try await next(attachment.updates)))
            await #expect(throws: WaitError.self) {
                _ = try await next(attachment.updates, timeout: .milliseconds(100))
            }
            await host.detach(attachment.id)
            #expect(updates.count == 1)
            guard case .bytes(let latest) = try #require(updates.last) else {
                Issue.record("Latest buffered element must recover independently"); return
            }
            let replica = ReplicaTerminal(columns: 80, rows: 24)
            replica.feed(latest)
            let expected = try CanonicalScreen(columns: 80, rows: 24)
            expected.feed(Array((1...75).map { "\($0)\r\n" }.joined().utf8))
            expectConverged(expected, replica, historyLines: 2_000)
        }
    }

    @Test func consumedPresentationsStayOrderedAndIncremental() async throws {
        try await withHost { host in
            let session = try await host.create(spec("stty -echo; printf '\\033]2;ready\\007'; while read line; do printf '%s\\r\\n' \"$line\"; done"))
            try await eventually { await host.sessions().first?.title == "ready" }
            let attachment = try await host.attach(session.id)
            let replica = try await replica(attachment)
            for index in 1...5 {
                try await host.sendInput(Array("ordered-\(index)\n".utf8), to: session.id)
                let update = try #require(try await next(attachment.updates))
                guard case .bytes(let bytes) = update else { Issue.record("Expected presentation"); return }
                #expect(!bytes.starts(with: Array("\u{1B}[?1049l".utf8)), "Healthy consumption must not force full resyncs")
                replica.feed(bytes)
                for row in 0..<index {
                    #expect(replica.terminal.getLine(row: row)?.translateToString(trimRight: true) == "ordered-\(row + 1)")
                }
            }
            #expect(replica.emitted.isEmpty)
            await host.detach(attachment.id)
        }
    }

    @Test(HeavyTestScope()) func styledHistoryStalledConsumerRetainsOnlyLatestPresentation() async throws {
        let queue = DispatchQueue(label: "MuxHaven.test.styled-lag")
        let (_, changes) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let state = try queue.sync {
            try HostedTerminal.State(spec: TerminalLaunchSpec(
                // Fixture lifetime belongs to finish(), not a wall-clock sleep that
                // can expire while the large presentation is still being encoded.
                executable: "/bin/sh", arguments: ["-c", "exec /bin/cat >/dev/null"],
                workingDirectory: "/tmp", title: "Styled", harness: .shell,
                columns: 512, rows: 256), queue: queue, changes: changes)
        }
        defer { queue.sync { state.finish() } }
        // 2,000 history rows plus a full viewport, with 64 truecolor style runs per row.
        let row = Array(String(repeating:
            "\u{1B}[1;38;2;123;45;67;48;2;89;101;112mAAAAAAAA"
                + "\u{1B}[3;38;2;210;111;12;48;2;13;14;15mBBBBBBBB", count: 32).utf8)
        let attachment = queue.sync {
            for line in 0..<2_256 {
                if line > 0 { state.dataReceived(slice: [13, 10][...]) }
                state.dataReceived(slice: row[...])
            }
            return state.attach()
        }
        // Each update changes canonical state, and settles its incremental + recovery tick.
        // No consumer runs until all 70 updates have been encoded (> the original capacity).
        for index in 1...70 {
            queue.sync {
                state.dataReceived(slice: Array("\u{1B}[0m\u{1B}[256;1Hupdate-\(index)".utf8)[...])
            }
            try await Task.sleep(for: .milliseconds(40))
            let deadline = ContinuousClock.now + .seconds(5)
            while queue.sync(execute: { state.attachments[attachment.id]?.needsResync == true }) {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        var frames = 0, snapshots = 0, retainedBytes = 0
        var quiet = false
        let replica = ReplicaTerminal(columns: 512, rows: 256)
        for _ in 0..<66 {
            do {
                guard let update = try await next(attachment.updates, timeout: .milliseconds(150)) else { break }
                if case .bytes(let bytes) = update {
                    frames += 1
                    retainedBytes += bytes.count
                    if bytes.starts(with: Array("\u{1B}[?1049l\u{1B}[0m\u{1B}[H\u{1B}[2J\u{1B}[3J".utf8)) {
                        snapshots += 1
                    }
                    replica.feed(bytes)
                }
            } catch WaitError.timeout { quiet = true; break }
        }
        print("styled-lag-retained: frames=\(frames) snapshots=\(snapshots) bytes=\(retainedBytes)")
        #expect(frames == 1)
        #expect(snapshots == 1)
        #expect(retainedBytes > 4 * 1_024 * 1_024, "Fixture must exercise a large styled snapshot")
        #expect(retainedBytes <= 16 * 1_024 * 1_024, "One fixture snapshot, not a queue of giant resyncs")
        #expect(quiet, "A stalled consumer must not start a full-resync loop")
        queue.sync {
            #expect(state.preview(lines: 1).last?.hasPrefix("update-70") == true)
            expectConverged(state.screen, replica, historyLines: 2_000)
        }
        #expect(replica.emitted.isEmpty)
    }

    @Test func previewReturnsLastNonEmptyLines() async throws {
        try await withHost { host in
            let session = try await host.create(spec("printf 'a\\nb\\nc\\n\\n'; exec sleep 30"))
            try await eventually { try await host.preview(session.id, lines: 2) == ["b", "c"] }
            #expect(try await host.preview(session.id, lines: 50).count <= 10)
            #expect(try await host.preview(session.id, lines: -3) == ["c"])
            await #expect(throws: TerminalHostError.unknownTerminal) {
                _ = try await host.preview(TerminalSessionID(), lines: 2)
            }
            try await host.terminate(session.id); try await ended(host, session.id)
            #expect(try await host.preview(session.id, lines: 2) == ["b", "c"])
        }
    }

    @Test func sessionUpdatesEmitSnapshotThenChanges() async throws {
        try await withHost { host in
            let updates = await host.sessionUpdates()
            #expect(try await next(updates) == [])
            let session = try await host.create(spec("read line; exit 3"))
            let created = try await next(updates)
            #expect(created?.first?.id == session.id)
            #expect(created?.first?.process == .running)
            try await host.sendInput([13], to: session.id)
            try await ended(host, session.id)
            var snapshot = try await next(updates)
            while snapshot?.first?.process != .exited(code: 3) { snapshot = try await next(updates) }
            try await host.forget(session.id)
            #expect(try await next(updates) == [])
        }
    }

    @Test func catalogueIsThrottledAndKeepsOnlyLatestSnapshot() async throws {
        try await withHost { host in
            let updates = await host.sessionUpdates()
            #expect(try await next(updates) == [])
            let start = ContinuousClock.now
            let session = try await host.create(spec("read line; exit 0"))
            #expect(try await next(updates)?.first?.id == session.id)
            #expect(ContinuousClock.now - start >= .milliseconds(200))
            try await host.sendInput([13], to: session.id)
            try await ended(host, session.id)
            try await host.forget(session.id)
            try await Task.sleep(for: .milliseconds(550))
            #expect(try await next(updates) == [])
        }
    }

    @Test func lastActivityAdvancesOnOutput() async throws {
        try await withHost { host in
            let session = try await host.create(spec("sleep 1.5; printf x; exec sleep 30"))
            try await eventually { try await host.preview(session.id, lines: 1) == ["x"] }
            try await eventually { await host.sessions().first!.lastActivityAt > session.createdAt }
        }
    }

    @Test func inputActivityIsThrottled() async throws {
        try await withHost { host in
            let session = try await host.create(spec("stty -echo; exec sleep 30"))
            try await Task.sleep(for: .milliseconds(1100))
            try await host.sendInput([65], to: session.id)
            try await eventually { await host.sessions().first!.lastActivityAt > session.createdAt }
            let first = await host.sessions().first!.lastActivityAt
            try await host.sendInput([66, 67], to: session.id)
            try await Task.sleep(for: .milliseconds(100))
            #expect(await host.sessions().first!.lastActivityAt == first)
        }
    }

    @Test func launchPassesEnvironmentDirectoryAndArgv0() async throws {
        let host = LocalTerminalHost()
        var launch = spec("printf '%s\\n' \"$TERM\" \"$COLORTERM\" \"$MUXHAVEN_TERMINAL_ID\" \"$CUSTOM_TEST\" \"$0\"; pwd")
        launch.environment = ["TERM": "wrong", "COLORTERM": "wrong", "MUXHAVEN_TERMINAL_ID": "wrong", "CUSTOM_TEST": "present"]
        launch.argv0 = "custom-shell"
        let session = try await host.create(launch)
        try await ended(host, session.id)
        let lines = try await host.preview(session.id, lines: 10)
        #expect(Array(lines.prefix(5)) == ["xterm-256color", "truecolor", session.id.rawValue.uuidString, "present", "custom-shell"])
        #expect(lines.last == "/tmp" || lines.last == "/private/tmp")
    }

    @Test func titleBellAttentionAndExitArePublishedSafely() async throws {
        try await withHost { host in
            let session = try await host.create(spec("stty -echo; printf '\\033]2;ready\\007'; read line; printf '\\033]2;Build\\342\\200\\256\\342\\200\\213\\007'; read line; printf '\\007'; read line; printf '\\033]777;notify;Title;Body\\007'; read line; exit 3"))
            try await eventually { await host.sessions().first?.title == "ready" }
            let attachment = try await host.attach(session.id)
            _ = try await next(attachment.updates)
            var events: [PresentationUpdate] = []
            for expected in [PresentationUpdate.title("Build"), .bell, .attention("Title: Body"), .process(.exited(code: 3))] {
                try await host.sendInput([13], to: session.id)
                var update = try #require(try await next(attachment.updates))
                while update != expected {
                    events.append(update)
                    update = try #require(try await next(attachment.updates))
                }
                events.append(update)
            }
            try await ended(host, session.id)
            await host.detach(attachment.id)
            #expect(events.contains(.title("Build")))
            #expect(events.contains(.bell))
            #expect(events.contains(.attention("Title: Body")))
            #expect(events.contains(.process(.exited(code: 3))))
            #expect(await host.sessions().first?.title == "Build")
            #expect(await host.sessions().first?.activity == nil)
        }
    }

    @Test func unknownOperationsFail() async throws {
        let host = LocalTerminalHost(), id = TerminalSessionID()
        await #expect(throws: TerminalHostError.unknownTerminal) { _ = try await host.attach(id) }
        await #expect(throws: TerminalHostError.unknownTerminal) { try await host.sendInput([65], to: id) }
        await #expect(throws: TerminalHostError.unknownTerminal) { try await host.resize(id, columns: 80, rows: 24) }
        await #expect(throws: TerminalHostError.unknownTerminal) { try await host.terminate(id) }
        await #expect(throws: TerminalHostError.unknownTerminal) { try await host.forget(id) }
        await host.detach(UUID())
    }

    @Test func canonicalRepliesReachChildWithoutClientReplies() async throws {
        let host = LocalTerminalHost()
        let session = try await host.create(spec("stty -echo -icanon min 1 time 0; printf '\\033[6n'; dd bs=1 count=6 2>/dev/null | od -An -tx1"))
        try await ended(host, session.id)
        let reply = try await host.preview(session.id, lines: 1)
        #expect(reply.flatMap { $0.split(whereSeparator: \.isWhitespace) } == ["1b", "5b", "31", "3b", "31", "52"])
        let replica = try await replica(host.attach(session.id))
        #expect(replica.emitted.isEmpty)
    }

    @Test(arguments: [false, true], ["unfocus", "detach", "cancel"])
    func focusAggregatesAttachmentsAndUsesOrderedReplyPath(reporting: Bool, removal: String) async throws {
        try await withHost { host in
            let mode = reporting ? "\\033[?1004h" : ""
            // A newline is the barrier: capture every preceding reply, including unwanted repeats.
            let session = try await host.create(spec("stty raw -echo; printf '\(mode)\\033]2;ready\\007'; IFS= read -r line; printf '%s' \"$line\" | od -An -tx1"))
            try await eventually { await host.sessions().first?.title == "ready" }
            let one = try await host.attach(session.id)
            let two = try await host.attach(session.id)
            let replica = try await replica(one)
            #expect(!replica.terminal.inputStateSnapshot().focusReportingEnabled)
            #expect(replica.emitted.isEmpty)
            let unknown = UUID()
            await host.setFocus(unknown, focused: true)
            await host.setFocus(unknown, focused: false)
            await host.setFocus(one.id, focused: true)
            await host.setFocus(one.id, focused: true)
            await host.setFocus(two.id, focused: true)
            await host.setFocus(one.id, focused: false)
            await host.setFocus(two.id, focused: false)
            await host.setFocus(one.id, focused: true)
            await host.detach(two.id) // Removing an unfocused attachment must not change focus.
            switch removal {
            case "unfocus": await host.setFocus(one.id, focused: false)
            case "detach":
                await host.detach(one.id)
                await host.setFocus(one.id, focused: true) // A detached ID is unknown.
            default:
                let consumer = Task { for await _ in one.updates {} }
                consumer.cancel()
                await consumer.value
                await host.setFocus(one.id, focused: true) // A cancelled ID is unknown too.
            }
            try await host.sendInput([10], to: session.id)
            try await ended(host, session.id)
            let received = try await host.preview(session.id, lines: 10)
                .flatMap { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
            #expect(received == (reporting
                ? ["1b", "5b", "4f", "1b", "5b", "49", "1b", "5b", "4f", "1b", "5b", "49", "1b", "5b", "4f"]
                : []))
        }
    }

    @Test func titleAndActivityReachCatalogueSubscribers() async throws {
        try await withHost { host in
            var launch = spec("sleep 1.1; printf '\\033]2;Changed\\007x'; exec sleep 30")
            launch.title = "Initial\u{1B}\u{202E}\u{200B}" + String(repeating: "a", count: 250)
            let session = try await host.create(launch)
            #expect(session.title == "Initial" + String(repeating: "a", count: 193))
            let stream = await host.sessionUpdates()
            #expect(try await next(stream)?.first?.title == session.title)
            var update = try await next(stream)
            while update?.first?.title != "Changed" { update = try await next(stream) }
            #expect(update?.first?.lastActivityAt ?? .distantPast > session.createdAt)
            #expect(update?.first?.activity == nil)
        }
    }

    @Test func releasingHostFinishesAttachments() async throws {
        var host: LocalTerminalHost? = LocalTerminalHost()
        let session = try await host!.create(spec("exec sleep 30"))
        let attachment = try await host!.attach(session.id)
        _ = try await next(attachment.updates)
        weak let released = host
        host = nil
        try await eventually { released == nil }
        #expect(try await next(attachment.updates) == nil)
    }

    @Test func missingInterpreterRetainsRecordWithChildExitStatus() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("muxhaven-launch-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("missing-interpreter")
        try Data("#!/nonexistent/muxhaven-interpreter\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let host = LocalTerminalHost()
        var launch = spec(""); launch.executable = executable.path; launch.arguments = []
        let session = try await host.create(launch)
        #expect(session.process == .running || session.process == .starting)
        try await ended(host, session.id)
        let records = await host.sessions()
        #expect(records.map(\.id) == [session.id])
        // Pinned LocalProcess's child calls _exit(127) when execve fails.
        #expect(records.first?.process == .exited(code: 127))
    }

    @Test func legitimateExit127RetainsRecordWithoutReclassification() async throws {
        try await withHost { host in
            let session = try await host.create(spec("printf 'deliberate exit'; exit 127"))
            try await ended(host, session.id)
            let records = await host.sessions()
            #expect(records.map(\.id) == [session.id])
            #expect(records.first?.process == .exited(code: 127))
            #expect(try await host.preview(session.id, lines: 1) == ["deliberate exit"])
        }
    }

    @Test func createReturnsLaunchRecordEvenIfChildAlreadyExited() async throws {
        for _ in 0..<100 {
            let terminal = try HostedTerminal(spec: spec("exec /usr/bin/true"))
            // Delay the caller after launch, exactly the scheduling window create can encounter.
            try await Task.sleep(for: .milliseconds(20))
            #expect(terminal.initialSession.process == .running)
        }
    }

    @Test func repeatedTerminationIsIdempotentWhileAwaitingExit() async throws {
        try await withHost { host in
            // Finite fallback: even a failing assertion leaves no blocked shell or job behind.
            let session = try await host.create(spec("trap '' TERM HUP; printf ready; sleep 1; exit 23"))
            try await eventually { try await host.preview(session.id, lines: 1) == ["ready"] }
            let attachment = try await host.attach(session.id)
            _ = try await next(attachment.updates)
            await host.detach(attachment.id)
            #expect(await host.sessions().first?.process == .running)
            let observer = try await host.attach(session.id)
            _ = try await next(observer.updates)
            try await host.terminate(session.id)
            #expect(try await next(observer.updates) == .process(.terminating))
            try await host.terminate(session.id)
            await #expect(throws: WaitError.self) {
                _ = try await next(observer.updates, timeout: .milliseconds(100))
            }
            #expect(await host.sessions().first?.process == .terminating)
            await #expect(throws: TerminalHostError.stillRunning) { try await host.forget(session.id) }
            await #expect(throws: TerminalHostError.notRunning) { try await host.sendInput([13], to: session.id) }
            try await ended(host, session.id)
            #expect(await host.sessions().first?.process == .exited(code: 23))
            // Only the real exit callback may report exited; no speculative three-second state.
            try await host.terminate(session.id)
            await host.detach(observer.id)
            try await host.forget(session.id)
            #expect(await host.sessions().isEmpty)
        }
    }

    @Test func firstImmediateOutputRecordsActivity() async throws {
        let host = LocalTerminalHost()
        let session = try await host.create(spec("printf instant"))
        try await ended(host, session.id)
        let record = try #require(await host.sessions().first)
        #expect(record.lastActivityAt > session.createdAt)
    }

    @Test func releasingHostDuringOutputFinishesAttachments() async throws {
        for _ in 0..<10 {
            var host: LocalTerminalHost? = LocalTerminalHost()
            let session = try await host!.create(spec("read gate; seq 1 20000; exec sleep 30"))
            let attachment = try await host!.attach(session.id)
            _ = try await next(attachment.updates)
            try await host!.sendInput([13], to: session.id)
            host = nil
            var finished = false
            for _ in 0..<65 {
                if try await next(attachment.updates) == nil { finished = true; break }
            }
            #expect(finished)
        }
    }

    @Test func unreadCanonicalReplyFloodIsStopped() async throws {
        try await withHost { host in
            let queries = String(repeating: "\\033[6n", count: 64)
            let session = try await host.create(spec("stty raw -echo; printf '\\033]2;ready\\007'; read gate; i=0; while [ \"$i\" -lt 2000 ]; do printf '\(queries)'; i=$((i+1)); done; exec sleep 30"))
            try await eventually { await host.sessions().first?.title == "ready" }
            try await host.sendInput([10], to: session.id)
            // The child never reads its raw input. A reply budget overflow must stop writing
            // and request termination, rather than queue every response in DispatchIO.
            try await eventually { await host.sessions().first?.process != .running }
            await #expect(throws: TerminalHostError.notRunning) {
                try await host.sendInput([65], to: session.id)
            }
            try await ended(host, session.id)
            #expect(await host.sessions().first?.process == .exited(code: nil))
        }
    }

    @Test func userInputStaysOrderedAfterCanonicalReply() async throws {
        try await withHost { host in
            let session = try await host.create(spec("stty raw -echo; printf '\\033]2;ready\\007'; read gate; printf '\\033[6n\\033]2;queried\\007'; dd bs=1 count=9 2>/dev/null | od -An -tx1"))
            try await eventually { await host.sessions().first?.title == "ready" }
            try await host.sendInput([10], to: session.id)
            try await eventually { await host.sessions().first?.title == "queried" }
            try await host.sendInput([65, 66], to: session.id)
            try await host.sendInput([67], to: session.id)
            try await ended(host, session.id)
            let reply = try await host.preview(session.id, lines: 1)
            #expect(reply.flatMap { $0.split(whereSeparator: \.isWhitespace) } == ["1b", "5b", "31", "3b", "31", "52", "41", "42", "43"])
        }
    }

    @Test(arguments: [false, true])
    func quietSynchronizedOutputExpiresWithoutMorePTYData(exits: Bool) async throws {
        try await withHost { host in
            let tail = exits ? "exit 3" : "exec sleep 30"
            let session = try await host.create(spec("stty -echo; printf '\\033]2;ready\\007'; read gate; printf '\\033[?2026hquiet'; \(tail)"))
            try await eventually { await host.sessions().first?.title == "ready" }
            let attachment = try await host.attach(session.id)
            let replica = try await replica(attachment)
            #expect(replica.terminal.getLine(row: 0)?.translateToString(trimRight: true) == "")
            try await host.sendInput([13], to: session.id)
            try await eventually { try await host.preview(session.id, lines: 1) == ["quiet"] }
            if exits { try await ended(host, session.id) }
            try await Task.sleep(for: .milliseconds(1400))
            #expect(await host.sessions().first?.process == (exits ? .exited(code: 3) : .running))
            await host.detach(attachment.id)
            for await update in attachment.updates {
                if case .bytes(let bytes) = update { replica.feed(bytes) }
            }
            let expected = try CanonicalScreen(columns: 80, rows: 24)
            expected.feed(Array("quiet".utf8))
            expectConverged(expected, replica, historyLines: 0)
            #expect(replica.emitted.isEmpty)
        }
    }
}
