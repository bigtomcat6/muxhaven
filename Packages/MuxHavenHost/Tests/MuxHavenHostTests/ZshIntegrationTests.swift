import Foundation
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost
import Testing
#if canImport(Darwin)
import Darwin

@Suite(.serialized)
struct ZshIntegrationTests {
    // These tests observe files from owned executable fakes and actual ingress, never shell text status.
    private final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [StatusIngressMessage] = []
        func receive(_ value: StatusIngressMessage) { lock.withLock { values.append(value) } }
        var messages: [StatusIngressMessage] { lock.withLock { values } }
        func events() throws -> [ShellIntegrationEvent] {
            try messages.map { try JSONDecoder().decode(ShellIntegrationEvent.self, from: $0.payload) }
        }
        func waitForEvents(count: Int) async throws -> [ShellIntegrationEvent] {
            let deadline = ContinuousClock.now + .milliseconds(250)
            // Hook exit/file markers do not acknowledge the independent socket worker's delivery.
            while messages.count < count, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let received = try events()
            try #require(received.count == count)
            return received
        }
    }

    private final class Shell {
        let base: URL
        let home: URL
        let user: URL
        let bin: URL
        let host: LocalTerminalHost
        let inbox = Inbox()
        let server: StatusIngressServer
        var id: TerminalSessionID?
        var environment: [String: String]

        init(integration: Bool = true, hook: URL? = nil, userRC: String = "", originalDirectory: Bool = true,
             savedIntegration: Bool? = nil) throws {
            base = try PrivateRuntimeDirectory.prepare(at: URL(fileURLWithPath: "/tmp").appendingPathComponent("z5-" + UUID().uuidString.prefix(6)))
            home = try PrivateRuntimeDirectory.prepare(at: base.appendingPathComponent("home a b'c é"))
            user = originalDirectory ? try PrivateRuntimeDirectory.prepare(at: base.appendingPathComponent("dot a b'c 雪")) : home
            bin = try PrivateRuntimeDirectory.prepare(at: base.appendingPathComponent("bin a'b é"))
            var root = URL(fileURLWithPath: #filePath)
            for _ in 0..<5 { root.deleteLastPathComponent() }
            let builtHook = root.appendingPathComponent(".build/debug/muxhaven-hook")
            let sink = base.appendingPathComponent("s")
            let observerHook = base.appendingPathComponent("observer-hook")
            // Observe shell announcements separately; the Host now owns its runtime socket.
            try Data(("#!/bin/sh\nexport MUXHAVEN_STATUS_SOCKET=" + Self.quote(sink.path)
                + "\nprintf '%s\\n' \"$*\" >> \"$TEST_ROOT/hook-calls\""
                + "\nexec " + Self.quote(builtHook.path) + " \"$@\"\n").utf8).write(to: observerHook)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: observerHook.path)
            let executable = hook ?? observerHook
            let runtimeBase = try PrivateRuntimeDirectory.prepare(at: base.appendingPathComponent("runtime a'b é"))
            let configuration: HostConfiguration
            if let savedIntegration {
                let store = PreferencesStore.applicationStore(in: home)
                try store.save(Preferences(shellIntegration: savedIntegration))
                configuration = HostConfiguration(preferences: store.load(), hookExecutable: executable, runtimeBase: runtimeBase)
            } else {
                configuration = HostConfiguration(hookExecutable: executable, shellIntegration: integration, runtimeBase: runtimeBase)
            }
            host = LocalTerminalHost(configuration: configuration)
            let runtime = try #require(FileManager.default.contentsOfDirectory(at: runtimeBase, includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix("MuxHaven-") })
            server = StatusIngressServer(socketURL: sink, onMessage: inbox.receive)
            try server.start()
            environment = ["HOME": home.path, "ZDOTDIR": originalDirectory ? user.path : "", "PATH": bin.path + ":/usr/bin:/bin",
                           "TEST_ROOT": base.path, "TEST_EXIT": "7", "TERM": "xterm-256color", "PS1": "", "PS2": "",
                           "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8", "LC_CTYPE": "en_US.UTF-8",
                           "ENV": "", "BASH_ENV": "", "XDG_CONFIG_HOME": home.appendingPathComponent(".config").path,
                           "CODEX_HOME": "", "TMUX": "", "STY": "", "ZELLIJ": "",
                           "MUXHAVEN_HOOK": "", "MUXHAVEN_RUNTIME": "", "MUXHAVEN_USER_ZDOTDIR": "", "MUXHAVEN_STARTUP": "",
                           "MUXHAVEN_STATUS_SOCKET": runtime.appendingPathComponent("s").path]
            for name in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
                let text = "print -r -- \(Self.quote(name)) >> \"$TEST_ROOT/sourced\"\n" + (name == ".zshrc" ? userRC : "")
                    + (name == ".zlogin" ? "print -r -- login > \"$TEST_ROOT/login\"\n" : "")
                try Data(text.utf8).write(to: user.appendingPathComponent(name))
            }
            let fake = #"""
            #!/bin/sh
            if [ "$1" = --version ]; then printf '1.19.4\n'; exit 0; fi
            printf '%s\000' "${0##*/}" "$ZDOTDIR" "${MUXHAVEN_STARTUP-unset}" "$@" >> "$TEST_ROOT/record"
            printf '\000' >> "$TEST_ROOT/record"
            for arg do
              if [ "$arg" = '__child' ]; then
                if [ -e "$TEST_ROOT/login" ]; then printf late > "$TEST_ROOT/order"; else printf early > "$TEST_ROOT/order"; fi
                printf '%s\n' "$ZDOTDIR" > "$TEST_ROOT/early-parent"
                /bin/zsh -i -c '/usr/bin/printenv ZDOTDIR > "$TEST_ROOT/early-child"'
              fi
              if [ "$arg" = '__wait' ]; then
                printf '%s' "$$" > "$TEST_ROOT/pid"
                exec /bin/sleep 30
              fi
              if [ "$arg" = '__background' ] || [ "$arg" = '__foreground' ]; then
                printf '%s\000' "$@" > "$TEST_ROOT/$arg-args"
                printf ready > "$TEST_ROOT/$arg-ready"
                while [ ! -e "$TEST_ROOT/$arg-release" ]; do /bin/sleep 0.01; done
              fi
            done
            exit "$TEST_EXIT"
            """#
            for name in ["claude", "codex", "opencode"] {
                let file = bin.appendingPathComponent(name)
                try Data(fake.utf8).write(to: file)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            }
        }

        static func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        func start(executable: String = "/bin/zsh", arguments: [String] = ["-l", "-i"], argv0: String? = nil, configuration: OpenCodeConfigurationReference? = nil) async throws {
            let session = try await host.create(TerminalLaunchSpec(executable: executable, arguments: arguments,
                environment: environment, workingDirectory: user.path, argv0: argv0, title: "Synthetic zsh", harness: .shell, openCodeConfiguration: configuration))
            id = session.id
        }
        func send(_ text: String) async throws { try await host.sendInput(Array(text.utf8), to: #require(id)) }
        func run(_ text: String) async throws {
            try await send(text + "; print -r -- ready > \"$TEST_ROOT/done\"\n")
            try await wait("done")
            try FileManager.default.removeItem(at: base.appendingPathComponent("done"))
        }
        func wait(_ name: String) async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while !FileManager.default.fileExists(atPath: base.appendingPathComponent(name).path), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(FileManager.default.fileExists(atPath: base.appendingPathComponent(name).path), "Timed out waiting for \(name)")
        }
        func text(_ name: String) throws -> String {
            let bytes = try Data(contentsOf: base.appendingPathComponent(name))
            return try #require(String(data: bytes, encoding: .utf8), "Non-UTF8 synthetic \(name): \(Array(bytes))")
        }
        func fields() throws -> [String] {
            try Data(contentsOf: base.appendingPathComponent("record")).split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        }
        func isolated(originalZDOTDIR: String?, command: String, arguments: [String] = ["-l", "-i"]) throws {
            let runtime = try HostRuntime(configuration: HostConfiguration(
                hookExecutable: base.appendingPathComponent("observer-hook"), shellIntegration: true, runtimeBase: base))
            defer { runtime.removeAll() }
            // Use a complete environment: TerminalLaunchSpec only overlays the Host's inherited one.
            var environment = environment
            environment["ZDOTDIR"] = originalZDOTDIR
            environment["MUXHAVEN_TERMINAL_ID"] = TerminalSessionID().rawValue.uuidString
            let spec = TerminalLaunchSpec(executable: "/bin/zsh", arguments: arguments, workingDirectory: user.path,
                title: "Isolated zsh", harness: .shell)
            environment.merge(ZshIntegration.environment(environment, spec: spec, runtime: runtime,
                terminalDirectory: try runtime.terminalDirectory(TerminalSessionID()))) { _, new in new }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = arguments + ["-c", command]
            process.environment = environment
            process.currentDirectoryURL = user
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }
        func close() async {
            if let id { try? await host.terminate(id) }
            let deadline = ContinuousClock.now + .seconds(5)
            while await host.sessions().contains(where: { $0.process.isLive }), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            await host.shutdown()
            server.stop()
            try? FileManager.default.removeItem(at: base)
        }
    }

    @Test func selectedConfigurationAlsoAppliesToExistingUserFunction() async throws {
        let shell = try Shell(userRC: "export OPENCODE_CONFIG=/synthetic/inherited.json\nopencode() { command opencode \"$@\"; }\n")
        do {
            let source = shell.base.appendingPathComponent("custom.json")
            try Data("{}".utf8).write(to: source)
            let fake = #"""
            #!/bin/sh
            printf '%s' "$OPENCODE_CONFIG" > "$TEST_ROOT/function-config"
            """#
            try Data(fake.utf8).write(to: shell.bin.appendingPathComponent("opencode"))
            try await shell.start(configuration: OpenCodeConfigurationReference(name: "Custom", path: source.path))
            try await shell.run("opencode")
            #expect(try shell.text("function-config") == source.path)
            try await shell.run("print -rn -- \"$OPENCODE_CONFIG\" > \"$TEST_ROOT/parent-config\"")
            #expect(try shell.text("parent-config") == "/synthetic/inherited.json")
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test(arguments: [false, true])
    func selectedConfigurationIsInvocationLocalAndReread(missingHook: Bool) async throws {
        let shell = try Shell(userRC: "export OPENCODE_CONFIG=/synthetic/inherited.json\n")
        do {
            let source = shell.base.appendingPathComponent("配置 a'b.jsonc")
            try Data("before".utf8).write(to: source)
            let reference = OpenCodeConfigurationReference(name: "Work", path: source.path)
            let fake = #"""
            #!/bin/sh
            printf '%s' "$OPENCODE_CONFIG" > "$TEST_ROOT/${0##*/}-config"
            if [ "${0##*/}" = opencode ]; then cat "$OPENCODE_CONFIG" > "$TEST_ROOT/content"; fi
            exit 0
            """#
            for name in ["claude", "codex", "opencode"] {
                try Data(fake.utf8).write(to: shell.bin.appendingPathComponent(name))
            }
            try await shell.start(configuration: reference)
            if missingHook { try await shell.run("MUXHAVEN_HOOK=/synthetic/missing-hook") }
            try await shell.run("opencode; claude; codex; print -rn -- \"$OPENCODE_CONFIG\" > \"$TEST_ROOT/parent-config\"")
            #expect(try shell.text("opencode-config") == source.path)
            #expect(try shell.text("parent-config") == "/synthetic/inherited.json")
            #expect(try shell.text("claude-config") == "/synthetic/inherited.json")
            #expect(try shell.text("codex-config") == "/synthetic/inherited.json")
            #expect(try shell.text("content") == "before")
            try Data("after".utf8).write(to: source)
            try await shell.run("opencode")
            #expect(try shell.text("content") == "after")
            #expect(try Data(contentsOf: source) == Data("after".utf8))
            let session = try #require(await shell.host.sessions().first)
            #expect(session.openCodeConfiguration == reference)
            try FileManager.default.removeItem(at: source)
            try await shell.run("opencode; print -r -- $? > \"$TEST_ROOT/config-exit\"")
            #expect(try shell.text("config-exit") != "0\n")
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test(arguments: [true, false])
    func savedLaunchPreferenceControlsRealHostShell(saved: Bool) async throws {
        let shell = try Shell(savedIntegration: saved)
        do {
            try await shell.start()
            try await shell.run("print -r -- $+functions[claude] $+functions[codex] $+functions[opencode] > \"$TEST_ROOT/functions\"; print -r -- \"${MUXHAVEN_HOOK-absent}\" \"${MUXHAVEN_USER_ZDOTDIR-absent}\" \"${MUXHAVEN_RUNTIME-absent}\" > \"$TEST_ROOT/variables\"; opencode --prompt 'saved preference'")
            // Claude is never wrapped in a normal shell. Only Codex and OpenCode
            // inherit the launch-scoped integration.
            #expect(try shell.text("functions") == (saved ? "0 1 1\n" : "0 0 0\n"))
            if saved {
                #expect(try shell.fields().contains("--port"))
                #expect(try await shell.inbox.waitForEvents(count: 2).count == 2)
            } else {
                let variables = try shell.text("variables")
                let fields = try shell.fields()
                // The fixture explicitly clears inherited integration variables; plain zsh leaves them empty.
                #expect(variables == "  \n")
                #expect(fields == ["opencode", shell.user.path, "", "--prompt", "saved preference", "", ""])
                #expect(shell.inbox.messages.isEmpty)
                #expect(!FileManager.default.fileExists(atPath: shell.base.appendingPathComponent("hook-calls").path))
            }
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func explicitStandaloneRemainsUnmanaged() async throws {
        let shell = try Shell()
        do {
            let file = shell.bin.appendingPathComponent("opencode")
            let body = #"""
            #!/bin/sh
            if [ "$1" = --version ]; then printf '2.1.4\n'; exit 0; fi
            printf '%s\000' "$@" > "$TEST_ROOT/v2-argv"
            printf '%s|%s' "$$" "$MUXHAVEN_OPENCODE_TUI_PID" > "$TEST_ROOT/v2-pid"
            printf '%s' "$OPENCODE_CLI_CONFIG_CONTENT" > "$TEST_ROOT/v2-config"
            exit 7
            """#
            try Data(body.utf8).write(to: file)
            try await shell.start()
            try await shell.run("opencode --standalone --prompt 'serve \"雪\"'")
            let argv = try Data(contentsOf: shell.base.appendingPathComponent("v2-argv"))
                .split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
            #expect(argv == ["--standalone", "--prompt", "serve \"雪\""])
            let pids = try shell.text("v2-pid").split(separator: "|")
            #expect(pids.count == 1)
            #expect(try shell.text("v2-config").isEmpty)
            #expect(shell.inbox.messages.isEmpty)
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    // Exercise the zsh admission gate with a synthetic shared-launch receipt; no OpenCode process starts.
    private func receiptHook(in shell: Shell, version: String) throws -> URL {
        let hook = shell.base.appendingPathComponent("receipt-hook")
        let body = #"""
        #!/bin/sh
        if [ "$1" = opencode-launch-v3 ]; then
          printf '%s\000' revision=3 "executable=$2" profile=v2_1_4 "version=\#(version)" port= bridge=synthetic configuration-key=OPENCODE_CLI_CONFIG_CONTENT configuration-value=synthetic --
          exit 0
        fi
        printf '%s\n' "$*" >> "$TEST_ROOT/hook-args"
        exit 7
        """#
        try Data(body.utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        return hook
    }

    @Test(arguments: ["2.1.4", "2.2.7", "2.3.0", "2.3.99", "2.4.0", "2.4.99"])
    func sharedLaunchAcceptsHistoricalStableAndTrialVersions(_ version: String) async throws {
        let shell = try Shell()
        do {
            let hook = try receiptHook(in: shell, version: version)
            let executable = shell.bin.appendingPathComponent("opencode")
            try await shell.start()
            try await shell.run("MUXHAVEN_HOOK=\(Shell.quote(hook.path)) MUXHAVEN_OPENCODE_EXECUTABLE=\(Shell.quote(executable.path)) opencode 'sample'; print -r -- $? > \"$TEST_ROOT/status\"")
            #expect(try shell.text("status") == "7\n")
            #expect(try shell.text("hook-args").hasPrefix("opencode-exec-v3 synthetic -- "))
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test(arguments: ["2.3.0-beta", "2.3.0+build", "2.4.0-rc.1", "2.4.0+build.7", "2.5.0", "2.10.0"])
    func sharedLaunchRejectsUnstableTrialAndFutureVersions(_ version: String) async throws {
        let shell = try Shell()
        do {
            let hook = try receiptHook(in: shell, version: version)
            let executable = shell.bin.appendingPathComponent("opencode")
            try await shell.start()
            try await shell.run("MUXHAVEN_HOOK=\(Shell.quote(hook.path)) MUXHAVEN_OPENCODE_EXECUTABLE=\(Shell.quote(executable.path)) opencode 'sample'; print -r -- $? > \"$TEST_ROOT/status\"")
            #expect(try shell.text("status") == "1\n")
            #expect(!FileManager.default.fileExists(atPath: shell.base.appendingPathComponent("hook-args").path))
            #expect(!FileManager.default.fileExists(atPath: shell.base.appendingPathComponent("record").path))
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func userStartupFilesAreSourcedAndTypedArgumentsAreIntegrated() async throws {
        let shell = try Shell()
        do {
            let names = [".zshenv", ".zprofile", ".zshrc", ".zlogin"]
            let originalFiles = try names.map { try Data(contentsOf: shell.user.appendingPathComponent($0)) }
            try await shell.start()
            try await shell.run("opencode --prompt 'a b' 'quote\"雪'")
            #expect(try shell.text("sourced").split(separator: "\n") == [".zshenv", ".zprofile", ".zshrc", ".zlogin"])
            let fields = try shell.fields()
            #expect(Array(fields.prefix(4)) == ["opencode", shell.user.path, "unset", "--port"])
            #expect(Array(fields.suffix(7)) == ["--hostname", "127.0.0.1", "--prompt", "a b", "quote\"雪", "", ""])
            let events = try await shell.inbox.waitForEvents(count: 2)
            if case .openCodeStart(let port, let context) = events[0] { #expect(port == Int(fields[4])); #expect(context.home == shell.home.path); #expect(context.isValid) }
            else { Issue.record("Missing OpenCode start") }
            #expect(events[1] == .end(.opencode, exitStatus: 7))
            #expect(try names.map { try Data(contentsOf: shell.user.appendingPathComponent($0)) } == originalFiles)
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test(arguments: ["unset", "home", "custom", "empty"])
    func originalZdotdirStateReachesStartupTypedHarnessAndChildren(_ mode: String) async throws {
        let shell = try Shell(originalDirectory: mode == "custom")
        do {
            let original: String? = mode == "unset" ? nil : mode == "empty" ? "" : shell.user.path
            // Preserve the existing integration policy that normalizes an explicit empty value to HOME.
            let expected = mode == "unset" ? "|\n" : "x|" + shell.user.path + "\n"
            // The fake records parameter presence, not just its value, before launching a real child zsh.
            let fake = #"""
            #!/bin/sh
            printf '%s|%s\n' "${ZDOTDIR+x}" "${ZDOTDIR-}" >> "$TEST_ROOT/harness-state"
            /bin/zsh -l -i -c '{ printf "%s|" "${ZDOTDIR+x}"; /usr/bin/printenv ZDOTDIR || printf "\n"; } >> "$TEST_ROOT/harness-child-state"; print -r -- $+functions[claude] >> "$TEST_ROOT/child-functions"'
            exit 7
            """#
            let file = shell.bin.appendingPathComponent("claude")
            try Data(fake.utf8).write(to: file)
            for name in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
                let file = shell.user.appendingPathComponent(name)
                var text = try String(contentsOf: file, encoding: .utf8)
                text += "{ printf '%s|' \"${ZDOTDIR+x}\"; /usr/bin/printenv ZDOTDIR || printf '\\n'; } >> \"$TEST_ROOT/stage-state\"\n"
                if name == ".zshrc" {
                    text += "typeset USER_RC_VALUE=kept\n"
                }
                try Data(text.utf8).write(to: file)
            }
            shell.environment["MUXHAVEN_STARTUP"] = try JSONEncoder().encode(["claude"]).base64EncodedString()
            shell.environment["ZDOTDIR"] = original
            try await shell.start()
            try await shell.run(#"""
            { printf '%s|' "${ZDOTDIR+x}"; /usr/bin/printenv ZDOTDIR || printf '\n'; } > "$TEST_ROOT/parent-state"
            /bin/zsh -l -i -c '{ printf "%s|" "${ZDOTDIR+x}"; /usr/bin/printenv ZDOTDIR || printf "\n"; } > "$TEST_ROOT/child-state"; print -r -- $+functions[claude] >> "$TEST_ROOT/child-functions"'
            claude; print -r -- $? > "$TEST_ROOT/typed-status"
            { printf '%s|' "${ZDOTDIR+x}"; /usr/bin/printenv ZDOTDIR || printf '\n'; } >> "$TEST_ROOT/parent-state"
            print -r -- "$USER_RC_VALUE" "${MUXHAVEN_STARTUP-unset}" > "$TEST_ROOT/own-rc"
            """#)
            #expect(try shell.text("parent-state") == expected + expected)
            #expect(try shell.text("child-state") == expected)
            #expect(try shell.text("harness-state") == expected + expected)
            #expect(try shell.text("harness-child-state") == expected + expected)
            #expect(try shell.text("child-functions").split(separator: "\n").allSatisfy { $0 == "0" })
            #expect(try shell.text("typed-status") == "7\n")
            #expect(try shell.text("own-rc") == "kept unset\n")
            // All four files run in the parent, the direct child and both harness children.
            #expect(try shell.text("sourced").split(separator: "\n").count == 16)
            #expect(try shell.text("stage-state") == String(repeating: expected, count: 16))
            // Claude started from a normal shell is the user's own program; it
            // is not wrapped and produces no MuxHaven status events.
            #expect(shell.inbox.messages.isEmpty)
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test(arguments: [".zshenv", ".zprofile", ".zshrc"])
    func disabledRcsRestoresUnsetBeforeLaterStartupStops(_ file: String) async throws {
        let shell = try Shell(originalDirectory: false)
        do {
            try Data("unsetopt rcs\n".utf8).write(to: shell.user.appendingPathComponent(file))
            try shell.isolated(originalZDOTDIR: nil, command: #"""
            print -r -- "${ZDOTDIR+x}|${ZDOTDIR-}" > "$TEST_ROOT/parent-state"
            /bin/zsh -l -i -c 'print -r -- "${ZDOTDIR+x}|${ZDOTDIR-}" > "$TEST_ROOT/child-state"'
            """#)
            #expect(try shell.text("parent-state") == "|\n")
            #expect(try shell.text("child-state") == "|\n")
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test(arguments: [["-l"], ["-i"], ["-l", "-i", "-f"]])
    func unsupportedFormsLeaveOriginalUnset(_ arguments: [String]) async throws {
        let shell = try Shell(originalDirectory: false)
        do {
            try shell.isolated(originalZDOTDIR: nil, command: #"""
            print -r -- "${ZDOTDIR+x}|${ZDOTDIR-}" > "$TEST_ROOT/parent-state"
            /bin/zsh -l -i -c 'print -r -- "${ZDOTDIR+x}|${ZDOTDIR-}" > "$TEST_ROOT/child-state"'
            """#, arguments: arguments)
            #expect(try shell.text("parent-state") == "|\n")
            #expect(try shell.text("child-state") == "|\n")
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func privateInstallationRefusesLinksAndUnsafeFiles() throws {
        let base = try PrivateRuntimeDirectory.prepare(at: URL(fileURLWithPath: "/tmp/z5-" + UUID().uuidString.prefix(6)))
        defer { try? FileManager.default.removeItem(at: base) }
        try ZshIntegration.install(in: base)
        for name in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
            let info = try FileManager.default.attributesOfItem(atPath: base.appendingPathComponent(name).path)
            #expect((info[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            #expect((info[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid())
        }
        try ZshIntegration.install(in: base)
        let target = base.appendingPathComponent("keep")
        try Data("unchanged".utf8).write(to: target)
        let file = base.appendingPathComponent(".zshenv")
        for kind in ["symlink", "hardlink", "fifo", "public"] {
            try FileManager.default.removeItem(at: file)
            switch kind {
            case "symlink": try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
            case "hardlink": try FileManager.default.linkItem(at: target, to: file)
            case "fifo": try #require(mkfifo(file.path, 0o600) == 0)
            default: try Data().write(to: file); try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            }
            #expect(throws: (any Error).self) { try ZshIntegration.install(in: base) }
            #expect(try String(contentsOf: target, encoding: .utf8) == "unchanged")
        }
        let link = base.appendingPathComponent("linked-directory")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: base)
        #expect(throws: (any Error).self) { try ZshIntegration.install(in: link) }
    }

    @Test func oldBackgroundEndCannotEndOverlappingForegroundOfSameKind() async throws {
        let shell = try Shell()
        do {
            try await shell.start()
            try await shell.send("{ opencode __background; print -r -- $? > \"$TEST_ROOT/background-status\"; } &\n")
            try await shell.wait("__background-ready")
            try await shell.send("opencode __foreground; print -r -- $? > \"$TEST_ROOT/foreground-status\"; wait; print ready > \"$TEST_ROOT/done\"\n")
            try await shell.wait("__foreground-ready")
            try Data().write(to: shell.base.appendingPathComponent("__background-release"))
            try await shell.wait("background-status")
            // The background wrapper has returned while the foreground command is still held.
            let events = try await shell.inbox.waitForEvents(count: 1)
            let queue = DispatchQueue(label: "overlap-router")
            let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session, onChange: {})
            queue.sync {
                for event in events { router.receive(event, at: Date()) }
                #expect(router.activity?.ended == false)
                router.terminalEnded()
            }
            #expect(try shell.text("__background-args") == "__background\0")
            try Data().write(to: shell.base.appendingPathComponent("__foreground-release"))
            try await shell.wait("done")
            let complete = try await shell.inbox.waitForEvents(count: 2)
            #expect(complete[0] == events[0])
            #expect(complete[1] == .end(.opencode, exitStatus: 7))
            #expect(try shell.text("background-status") == "7\n")
            #expect(try shell.text("foreground-status") == "7\n")
            #expect(try shell.text("hook-calls").split(separator: "\n").count == 4)
        } catch {
            try? Data().write(to: shell.base.appendingPathComponent("__background-release"))
            try? Data().write(to: shell.base.appendingPathComponent("__foreground-release"))
            await shell.close(); throw error
        }
        await shell.close()
    }

    @Test(arguments: ["(opencode 'plain subshell' '')", "value=$(opencode 'plain subshell' '')"])
    func subshellsHaveNoArgumentsOrAnnouncements(_ command: String) async throws {
        let shell = try Shell()
        do {
            try await shell.start()
            try await shell.run(command + "; print -r -- $? > \"$TEST_ROOT/status\"")
            #expect(try shell.fields() == ["opencode", shell.user.path, "unset", "plain subshell", "", "", ""])
            #expect(try shell.text("status") == "7\n")
            #expect(!FileManager.default.fileExists(atPath: shell.base.appendingPathComponent("hook-calls").path))
            #expect(shell.inbox.messages.isEmpty)
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func directBackgroundFunctionRunsPlainAndPreservesStatus() async throws {
        let shell = try Shell()
        do {
            try await shell.start()
            try await shell.run("opencode 'plain background' '' & pid=$!; wait $pid; print -r -- $? > \"$TEST_ROOT/status\"")
            #expect(try shell.fields() == ["opencode", shell.user.path, "unset", "plain background", "", "", ""])
            #expect(try shell.text("status") == "7\n")
            #expect(!FileManager.default.fileExists(atPath: shell.base.appendingPathComponent("hook-calls").path))
            #expect(shell.inbox.messages.isEmpty)
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func userUnsetVariableOptionDoesNotDisableIntegration() async throws {
        let shell = try Shell(userRC: "unset TMUX STY ZELLIJ\nsetopt nounset\n")
        do {
            try await shell.start()
            try await shell.run("opencode 'user option'")
            #expect(try shell.fields().contains("--port"))
            let events = try await shell.inbox.waitForEvents(count: 2)
            if case .openCodeStart(let port, let context) = events[0] { #expect((1...65535).contains(port)); #expect(context.home == shell.home.path); #expect(context.isValid) }
            else { Issue.record("Missing OpenCode start") }
            #expect(events[1] == .end(.opencode, exitStatus: 7))
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func userStartupTypesetAndPathChangesRemainInTheLoginShell() async throws {
        let shell = try Shell(userRC: "typeset USER_STARTUP_VALUE=kept\ntypeset -U path\npath+=(\"/synthetic path a'b é\")\n")
        do {
            try await shell.start()
            try await shell.run("print -r -- \"${USER_STARTUP_VALUE-absent}\" > \"$TEST_ROOT/value\"; print -r -- \"$PATH\" > \"$TEST_ROOT/path\"")
            #expect(try shell.text("value") == "kept\n")
            #expect(try shell.text("path").hasSuffix(":/synthetic path a'b é\n"))
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test(arguments: [".zshenv", ".zshrc"])
    func disablingLaterStartupFilesCannotLeakRuntimeZdotdir(_ file: String) async throws {
        let shell = try Shell()
        do {
            try Data("unsetopt rcs\n".utf8).write(to: shell.user.appendingPathComponent(file))
            try await shell.start()
            try await shell.run("/usr/bin/printenv ZDOTDIR > \"$TEST_ROOT/zdotdir\"")
            #expect(try shell.text("zdotdir") == shell.user.path + "\n")
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test(arguments: ["codex", "opencode"])
    func integratedHarnessesPreserveArgumentsAndExitStatus(_ name: String) async throws {
        let shell = try Shell()
        do {
            try await shell.start()
            try await shell.run("\(name) '' 'a b' \"a'b雪\"; print -r -- $? > \"$TEST_ROOT/status\"; print -r -- \"$ZDOTDIR\" > \"$TEST_ROOT/zdotdir\"")
            #expect(try shell.text("status") == "7\n")
            #expect(try shell.text("zdotdir") == shell.user.path + "\n")
            let fields = try shell.fields()
            #expect(Array(fields.prefix(3)) == [name, shell.user.path, "unset"])
            #expect(Array(fields.suffix(5)) == ["", "a b", "a'b雪", "", ""])
            if name == "opencode", !fields.contains("--port") {
                #expect(shell.inbox.messages.isEmpty, "Ambiguous positional argv passes through unchanged")
                await shell.close(); return
            }
            let events = try await shell.inbox.waitForEvents(count: 2)
            let kind: HarnessKind = name == "codex" ? .codexCLI : .opencode
            if kind == .opencode, case .openCodeStart(let port, let context) = events[0] {
                #expect((1...65535).contains(port))
                #expect(context.home == shell.home.path)
                #expect(context.isValid)
            } else if case .start(let started, let port) = events[0] {
                #expect(started == kind)
                #expect(port == nil)
            } else { Issue.record("Missing harness start") }
            #expect(events[1] == .end(kind, exitStatus: 7))
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func typedClaudeInAShellRunsAsTheUsersOwnProgram() async throws {
        let shell = try Shell()
        do {
            try await shell.start()
            try await shell.run("claude '' 'a b' \"a'b雪\"; print -r -- $? > \"$TEST_ROOT/status\"; print -r -- \"$ZDOTDIR\" > \"$TEST_ROOT/zdotdir\"")
            #expect(try shell.text("status") == "7\n")
            #expect(try shell.text("zdotdir") == shell.user.path + "\n")
            let fields = try shell.fields()
            #expect(fields == ["claude", shell.user.path, "unset", "", "a b", "a'b雪", "", ""])
            #expect(shell.inbox.messages.isEmpty)
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func codexArrayTablesKeepNotifyInjectionAndShellAnnouncements() async throws {
        let shell = try Shell()
        do {
            let configDir = shell.home.appendingPathComponent(".codex")
            try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let config = configDir.appendingPathComponent("config.toml")
            let text = """
            notify = ['synthetic notify', 'original argument']
            [[synthetic]]
            flag = true
            [[synthetic]]
            flag = false
            """
            try Data(text.utf8).write(to: config)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
            try await shell.start()
            try await shell.run("codex 'sample argument'; print -r -- $? > \"$TEST_ROOT/status\"")
            #expect(try shell.text("status") == "7\n")
            let fields = try shell.fields()
            let encoded = try #require(fields.first(where: { $0.hasPrefix("notify=") }))
            let notify = try JSONDecoder().decode([String].self, from: Data(encoded.dropFirst(7).utf8))
            #expect(notify == [shell.base.appendingPathComponent("observer-hook").path,
                               "codex-notify", "--", "synthetic notify", "original argument"])
            #expect(fields.contains("tui.notifications=true"))
            #expect(fields.contains("sample argument"))
            let events = try await shell.inbox.waitForEvents(count: 2)
            #expect(events == [.start(.codexCLI, port: nil), .end(.codexCLI, exitStatus: 7)])
            #expect(try String(contentsOf: config, encoding: .utf8) == text)
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func userFunctionsAndSameNameAliasesArePreserved() async throws {
        let shell = try Shell(userRC: "claude() { print -r -- mine > \"$TEST_ROOT/mine\"; return 9; }\nalias codex='codex'\nalias opencode='opencode --alias'\n")
        do {
            try await shell.start()
            try await shell.run("claude; print -r -- $? > \"$TEST_ROOT/status\"; codex 'alias argument'; opencode ''")
            #expect(try shell.text("mine") == "mine\n")
            #expect(try shell.text("status") == "9\n")
            let fields = try shell.fields()
            #expect(!fields.contains("claude"))
            #expect(fields.contains("tui.notifications=true"))
            #expect(fields.contains("--alias"))
            let events = try await shell.inbox.waitForEvents(count: 2)
            #expect(events == [.start(.codexCLI, port: nil), .end(.codexCLI, exitStatus: 7)])
            #expect(!fields.contains("--port"), "Unknown user alias options pass through unchanged")
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test(arguments: ["claude", "codex", "opencode"])
    func everyExistingUserFunctionRemainsUnmonitored(_ name: String) async throws {
        let shell = try Shell(userRC: "\(name)() { print -r -- \"$@\" > \"$TEST_ROOT/mine\"; return 9; }\n")
        do {
            try await shell.start()
            try await shell.run("\(name) 'my 雪'; print -r -- $? > \"$TEST_ROOT/status\"")
            #expect(try shell.text("mine") == "my 雪\n")
            #expect(try shell.text("status") == "9\n")
            #expect(shell.inbox.messages.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: shell.base.appendingPathComponent("record").path))
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func loginArgvZeroWiringAndCommandBypass() async throws {
        let shell = try Shell()
        do {
            try await shell.start(arguments: [], argv0: "-zsh")
            try await shell.run("opencode wired; command opencode bypass")
            let events = try await shell.inbox.waitForEvents(count: 2)
            if case .openCodeStart(let port, let context) = events[0] { #expect((1...65535).contains(port)); #expect(context.home == shell.home.path); #expect(context.isValid) }
            else { Issue.record("Missing wired OpenCode start") }
            #expect(events[1] == .end(.opencode, exitStatus: 7))
            let fields = try shell.fields()
            #expect(fields.contains("--port"))
            #expect(Array(fields.suffix(6)) == ["opencode", shell.user.path, "unset", "bypass", "", ""])
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test(arguments: ["off", "missing-hook", "tmux", "screen", "zellij", "noninteractive", "other-shell"])
    func unsupportedLaunchesRemainPlain(_ mode: String) async throws {
        let shell = try Shell(integration: mode != "off", hook: mode == "missing-hook" ? URL(fileURLWithPath: "/nonexistent/muxhaven-hook") : nil)
        do {
            if mode == "tmux" { shell.environment["TMUX"] = "synthetic" }
            if mode == "screen" { shell.environment["STY"] = "synthetic" }
            if mode == "zellij" { shell.environment["ZELLIJ"] = "synthetic" }
            if mode == "noninteractive" {
                try await shell.start(arguments: ["-l", "-c", "opencode ''; print ready > \"$TEST_ROOT/done\""])
                try await shell.wait("done")
            } else if mode == "other-shell" {
                try await shell.start(executable: "/bin/sh", arguments: ["-i"])
                try await shell.send("opencode ''; printf ready > \"$TEST_ROOT/done\"\n")
                try await shell.wait("done")
            } else {
                try await shell.start()
                try await shell.run("opencode ''; print -r -- \"${MUXHAVEN_HOOK-}\" > \"$TEST_ROOT/hook\"")
                #expect(try shell.text("hook") == "\n")
            }
            #expect(Array(try shell.fields().suffix(3)) == ["", "", ""])
            #expect(!(try shell.fields()).contains("--port"))
            #expect(shell.inbox.messages.isEmpty)
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func failedManagedQueryRefusesPartialArgumentsAndMissingHookFallsBack() async throws {
        let shell = try Shell()
        do {
            try await shell.start()
            let failed = shell.bin.appendingPathComponent("failed hook '雪")
            try Data("#!/bin/sh\nprintf 'port=1234\\000--wrong\\000'\nexit 1\n".utf8).write(to: failed)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: failed.path)
            try await shell.run("MUXHAVEN_HOOK=\(Shell.quote(failed.path)); opencode 'original' ''")
            #expect(!FileManager.default.fileExists(atPath: shell.base.appendingPathComponent("record").path))
            try await shell.run("MUXHAVEN_HOOK=/nonexistent/hook; opencode 'plain'")
            #expect(Array(try shell.fields().suffix(3)) == ["plain", "", ""])
            #expect(shell.inbox.messages.isEmpty)
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func unavailableAnnouncementsDoNotBlockTheCommand() async throws {
        let shell = try Shell()
        do {
            try await shell.start()
            shell.server.stop()
            try await shell.run("opencode; print -r -- $? > \"$TEST_ROOT/status\"")
            #expect(try shell.fields().contains("--port"))
            #expect(try shell.text("status") == "7\n")
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test(arguments: ["precmd", "scheduled", "line-init"])
    func startupWaitsForPromptToRestoreTerminalDescriptors(restoration: String) async throws {
        let rc = #"""
        exec {saved_stdin}<&0 {saved_stdout}>&1
        exec </dev/null >"$TEST_ROOT/instant-prompt-output"
        restore_instant_prompt() {
          exec 0<&$saved_stdin 1>&$saved_stdout
          exec {saved_stdin}<&- {saved_stdout}>&-
          precmd_functions=("${(@)precmd_functions:#restore_instant_prompt}")
        }
        defer_restore_instant_prompt() {
          zmodload zsh/sched
          sched +0 restore_instant_prompt
          precmd_functions=("${(@)precmd_functions:#defer_restore_instant_prompt}")
        }
        """#
        let restorationHook: String
        switch restoration {
        case "line-init": restorationHook = #"""
        # ZLE supplies its own stdin while invoking widgets; restore shell input
        # before entering it, and let the user's widget restore output last.
        restore_prompt_input() {
          exec 0<&$saved_stdin {saved_stdin}<&-
          precmd_functions=("${(@)precmd_functions:#restore_prompt_input}")
        }
        zle-line-init() {
          exec 1>&$saved_stdout {saved_stdout}>&-
          print ready > "$TEST_ROOT/user-line-init"
        }
        precmd_functions+=(restore_prompt_input)
        zle -N zle-line-init
        """#
        case "scheduled": restorationHook = "precmd_functions+=(defer_restore_instant_prompt)\n"
        default: restorationHook = "precmd_functions+=(restore_instant_prompt)\n"
        }
        let shell = try Shell(userRC: rc + "\n" + restorationHook)
        do {
            let fake = #"""
            #!/bin/sh
            if [ "$1" = --version ]; then printf '1.19.4\n'; exit 0; fi
            if [ -t 0 ] && [ -t 1 ]; then printf ready > "$TEST_ROOT/terminal-ready"; fi
            printf called >> "$TEST_ROOT/startup-calls"
            exit 0
            """#
            try Data(fake.utf8).write(to: shell.bin.appendingPathComponent("opencode"))
            let login = shell.user.appendingPathComponent(".zlogin")
            try Data("/usr/bin/printenv MUXHAVEN_STARTUP > \"$TEST_ROOT/login-startup\" || true\n".utf8).write(to: login)
            shell.environment["MUXHAVEN_STARTUP"] = try JSONEncoder().encode(["opencode"]).base64EncodedString()
            try await shell.start()
            try await shell.run("true")
            #expect(try shell.text("login-startup").isEmpty)
            #expect(FileManager.default.fileExists(atPath: shell.base.appendingPathComponent("terminal-ready").path))
            #expect(try shell.text("startup-calls") == "called")
            if restoration == "line-init" { #expect(try shell.text("user-line-init") == "ready\n") }
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func startupRefusesRedirectedTerminalInsteadOfStartingHiddenHarness() async throws {
        let shell = try Shell(userRC: "exec >\"$TEST_ROOT/redirected-output\"\n")
        do {
            shell.environment["MUXHAVEN_STARTUP"] = try JSONEncoder().encode(["opencode"]).base64EncodedString()
            try await shell.start()
            try await shell.run("true")
            #expect(!FileManager.default.fileExists(atPath: shell.base.appendingPathComponent("record").path))
            let preview = try await shell.host.preview(#require(shell.id), lines: 10).joined(separator: "\n")
            #expect(preview.contains("MuxHaven: automatic startup requires terminal input and output"))
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test(arguments: [true, false])
    func startupRunsOnceAndChildrenSeeOriginalDirectory(_ originalDirectory: Bool) async throws {
        let shell = try Shell(originalDirectory: originalDirectory)
        do {
            shell.environment["MUXHAVEN_STARTUP"] = try JSONEncoder().encode(["claude", "__child", "prompt a'b 雪", ""]).base64EncodedString()
            try await shell.start()
            try await shell.run("/bin/zsh -i -c 'print -r -- child > \"$TEST_ROOT/child\"'; print -r -- \"${MUXHAVEN_STARTUP-unset}\" > \"$TEST_ROOT/startup\"")
            let fields = try shell.fields()
            #expect(fields == ["claude", shell.user.path, "unset", "__child", "prompt a'b 雪", "", "", ""],
                    "Shell startup runs Claude once and passes its original arguments without private flags")
            #expect(try shell.text("startup") == "unset\n")
            #expect(try shell.text("child") == "child\n")
            #expect(try shell.text("order") == "late")
            #expect(try shell.text("early-parent") == shell.user.path + "\n")
            #expect(try shell.text("early-child") == shell.user.path + "\n")
            #expect(shell.inbox.messages.isEmpty)
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func failedStartupQueryDoesNotExecutePartialCommandOrLeakToChildren() async throws {
        let shell = try Shell()
        do {
            let failed = shell.bin.appendingPathComponent("failed-startup")
            try Data("#!/bin/sh\nprintf 'claude\\000wrong\\000'\nexit 1\n".utf8).write(to: failed)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: failed.path)
            // The helper is changed by the owned user file, before startup decoding.
            let rc = shell.user.appendingPathComponent(".zshrc")
            try Data("export MUXHAVEN_HOOK=\(Shell.quote(failed.path))\n".utf8).write(to: rc)
            shell.environment["MUXHAVEN_STARTUP"] = "synthetic"
            try await shell.start()
            try await shell.run("print -r -- \"${MUXHAVEN_STARTUP-unset}\" > \"$TEST_ROOT/startup\"")
            #expect(!FileManager.default.fileExists(atPath: shell.base.appendingPathComponent("record").path))
            #expect(try shell.text("startup") == "unset\n")
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test func plainNestedShellPreservesUnicodeDirectory() async throws {
        let shell = try Shell(integration: false)
        do {
            try await shell.start()
            try await shell.run("claude __child")
            #expect(try shell.text("early-parent") == shell.user.path + "\n")
            #expect(try shell.text("early-child") == shell.user.path + "\n")
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test(arguments: ["interrupt", "kill", "suspend"])
    func lifetimeAlwaysAnnouncesEndAndNextStartResets(_ action: String) async throws {
        let shell = try Shell()
        do {
            try await shell.start()
            try await shell.send("opencode __wait\n")
            try await shell.wait("pid")
            if action == "kill" { kill(try #require(Int32(shell.text("pid"))), SIGKILL) }
            else { try await shell.host.sendInput([action == "interrupt" ? 3 : 26], to: #require(shell.id)) }
            try await shell.run("print -r -- $? > \"$TEST_ROOT/status\"")
            let events = try await shell.inbox.waitForEvents(count: 2)
            if case .openCodeStart(let port, let context) = events[0] { #expect((1...65535).contains(port)); #expect(context.home == shell.home.path); #expect(context.isValid) }
            else { Issue.record("Missing first OpenCode start") }
            let expected: Int32 = action == "interrupt" ? 130 : action == "kill" ? 137 : 128 + SIGTSTP
            #expect(events[1] == .end(.opencode, exitStatus: expected))
            #expect(try shell.text("status") == "\(expected)\n")
            if action == "suspend" { try await shell.run("kill -KILL %1; wait %1 2>/dev/null") }
            try await shell.run("opencode next; print -r -- $? > \"$TEST_ROOT/status\"")
            let next = try await shell.inbox.waitForEvents(count: 4)
            #expect(Array(next.prefix(2)) == events)
            if case .openCodeStart(let port, let context) = next[2] { #expect((1...65535).contains(port)); #expect(context.home == shell.home.path); #expect(context.isValid) }
            else { Issue.record("Missing next OpenCode start") }
            #expect(next[3] == .end(.opencode, exitStatus: 7))
            #expect(try shell.text("status") == "7\n")
        } catch { await shell.close(); throw error }
        await shell.close()
    }

    @Test(arguments: [true, false])
    func terminalCanEndWhileHarnessRunsWithoutChangingPTYOwnership(_ terminate: Bool) async throws {
        let shell = try Shell()
        do {
            try await shell.start()
            try await shell.send(terminate ? "opencode __wait\n" : "opencode __wait &\n")
            try await shell.wait("pid")
            if terminate { _ = try await shell.inbox.waitForEvents(count: 1) }
            else { #expect(shell.inbox.messages.isEmpty) }
            if terminate { try await shell.host.terminate(#require(shell.id)) }
            else { try await shell.send("exit\nexit\n") }
            let deadline = ContinuousClock.now + .seconds(5)
            while await shell.host.sessions().contains(where: { $0.process.isLive }), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(await shell.host.sessions().allSatisfy { !$0.process.isLive })
            // A killed shell cannot promise an end datagram; Task 6 owns terminalEnded().
        } catch { await shell.close(); throw error }
        await shell.close()
    }
}
#endif
