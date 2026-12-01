import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenHost
#if canImport(Darwin)
import Darwin

@Suite(.serialized)
struct HostRuntimeTests {
    private final class Fixture {
        let base: URL
        init() throws {
            // A Host now binds its Unix socket here; keep its full path below sun_path capacity.
            base = URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath()
                .appendingPathComponent("hr-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
        }
        deinit { try? FileManager.default.removeItem(at: base) }
        func children() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
        }
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func privateDirectory(_ url: URL) throws {
        var info = stat()
        try #require(lstat(url.path, &info) == 0)
        #expect(info.st_mode & S_IFMT == S_IFDIR)
        #expect(info.st_mode & 0o7777 == 0o700)
        #expect(info.st_uid == geteuid())
    }

    private func launch(_ base: URL, command: String = "read gate") -> TerminalLaunchSpec {
        TerminalLaunchSpec(executable: "/bin/sh", arguments: ["-c", command],
                           environment: ["HOME": base.path], workingDirectory: base.path,
                           title: "Synthetic", harness: .shell)
    }

    private func ended(_ host: LocalTerminalHost, _ id: TerminalSessionID) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while await host.sessions().contains(where: { $0.id == id && $0.process.isLive }) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func hostOwnsRuntimeUntilDeinit() async throws {
        let fixture = try Fixture()
        var host: LocalTerminalHost? = LocalTerminalHost(configuration: .init(runtimeBase: fixture.base))
        let created = try fixture.children()
        #expect(created.count == 1, "A Host must immediately own a private instance runtime")
        weak let released = host
        host = nil
        #expect(released == nil)
        for root in created { #expect(!exists(root)) }
    }

    @Test func twoInstancesUseDistinctRoots() throws {
        let fixture = try Fixture()
        let one = try HostRuntime(configuration: .init(runtimeBase: fixture.base))
        let two = try HostRuntime(configuration: .init(runtimeBase: fixture.base))
        defer { one.removeAll(); two.removeAll() }
        #expect(one.root != two.root)
        #expect(one.generation != two.generation)
        #expect(one.socket.deletingLastPathComponent() == one.root)
        #expect(two.socket != one.socket)
        try privateDirectory(one.root)
        try privateDirectory(two.root)
        try privateDirectory(one.zshDirectory)
        one.removeAll()
        #expect(exists(two.root))
    }

    @Test func terminalDirectoryIsPrivate() throws {
        let fixture = try Fixture()
        let runtime = try HostRuntime(configuration: .init(runtimeBase: fixture.base))
        defer { runtime.removeAll() }
        let id = TerminalSessionID()
        let directory = try runtime.terminalDirectory(id)
        try privateDirectory(directory)
        #expect(directory.deletingLastPathComponent() == runtime.root)
        #expect(try runtime.terminalDirectory(id) == directory)
    }

    @Test func injectedExecutingGenerationOwnsAuthorizationAndRejectsPreviousHost() async throws {
        let fixture = try Fixture(), generation = UUID()
        let runtime = try HostRuntime(configuration: .init(runtimeBase: fixture.base), generation: generation)
        defer { runtime.removeAll() }
        let id = TerminalSessionID(), directory = try runtime.terminalDirectory(id)
        let authorization = try JSONDecoder().decode(OpenCodeServiceAuthorization.self,
            from: Data(contentsOf: directory.appendingPathComponent("opencode-service-auth.json")))
        #expect(authorization.hostGeneration == generation)
        let previous = try HostRuntime(configuration: .init(runtimeBase: fixture.base))
        defer { previous.removeAll() }
        #expect(previous.generation != generation)
        let stale = OpenCodeServiceAcquire(hostGeneration: previous.generation,
            launch: .init(terminalID: id, bridgeID: UUID()), authorization: authorization.token,
            executablePath: "/synthetic/not-executed", reportedVersion: "2.2.5",
            workingDirectory: fixture.base.path, environment: [:])
        await #expect(throws: OpenCodeServiceError.invalidRequest) {
            _ = try await runtime.authorizeServiceLaunch(stale,
                peer: .init(pid: getpid(), startedSeconds: 0, startedMicroseconds: 0))
        }
    }

    @Test func removeTerminalDeletesOnlyThatDirectory() throws {
        let fixture = try Fixture()
        let runtime = try HostRuntime(configuration: .init(runtimeBase: fixture.base))
        defer { runtime.removeAll() }
        let id = TerminalSessionID()
        let one = try runtime.terminalDirectory(id)
        let two = try runtime.terminalDirectory(TerminalSessionID())
        let file = one.appendingPathComponent("synthetic.json")
        try Data("{}".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        runtime.removeTerminal(TerminalSessionID())
        #expect(exists(one))
        runtime.removeTerminal(id)
        runtime.removeTerminal(id)
        #expect(!exists(one))
        #expect(exists(two))
        #expect(exists(runtime.zshDirectory))
    }

    @Test func removeAllDeletesRoot() throws {
        let fixture = try Fixture()
        let runtime = try HostRuntime(configuration: .init(runtimeBase: fixture.base))
        _ = try runtime.terminalDirectory(TerminalSessionID())
        runtime.removeAll()
        runtime.removeAll()
        #expect(!exists(runtime.root))
        #expect(exists(fixture.base))
        #expect(throws: (any Error).self) { try runtime.terminalDirectory(TerminalSessionID()) }
    }

    @Test func pathWithSpacesWorks() throws {
        let fixture = try Fixture()
        let base = fixture.base.appendingPathComponent("a b/ç")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let runtime = try HostRuntime(configuration: .init(runtimeBase: base))
        let terminal = try runtime.terminalDirectory(TerminalSessionID())
        try privateDirectory(terminal)
        runtime.removeAll()
        #expect(!exists(runtime.root))
        #expect(exists(base))
    }

    @Test func unsafeBasesAreRejectedWithoutModification() throws {
        let fixture = try Fixture()
        let link = fixture.base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.base)
        let file = fixture.base.appendingPathComponent("file")
        try Data("sentinel".utf8).write(to: file)
        for base in [link, file, fixture.base.appendingPathComponent("missing"),
                     URL(string: "https://example.invalid/runtime")!] {
            #expect(throws: (any Error).self) { try HostRuntime(configuration: .init(runtimeBase: base)) }
        }
        #expect(try String(contentsOf: file, encoding: .utf8) == "sentinel")
        #expect(try fixture.children().count == 2)
    }

    @Test func replacedTerminalIsNeitherReusedNorDeleted() throws {
        let fixture = try Fixture()
        let runtime = try HostRuntime(configuration: .init(runtimeBase: fixture.base))
        let id = TerminalSessionID()
        let original = try runtime.terminalDirectory(id)
        let moved = fixture.base.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: original, to: moved)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        #expect(throws: (any Error).self) { try runtime.terminalDirectory(id) }
        runtime.removeTerminal(id)
        #expect(exists(original))
        #expect(exists(moved))
        runtime.removeAll()
    }

    @Test func cleanupDoesNotFollowSymlinks() throws {
        let fixture = try Fixture()
        let runtime = try HostRuntime(configuration: .init(runtimeBase: fixture.base))
        let terminal = try runtime.terminalDirectory(TerminalSessionID())
        let outside = fixture.base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let sentinel = outside.appendingPathComponent("sentinel")
        try Data("keep".utf8).write(to: sentinel)
        try FileManager.default.createSymbolicLink(at: terminal.appendingPathComponent("link"), withDestinationURL: outside)
        runtime.removeAll()
        #expect(!exists(runtime.root))
        #expect(try String(contentsOf: sentinel, encoding: .utf8) == "keep")
    }

    @Test func replacedRootIsNeitherUsedNorDeleted() throws {
        let fixture = try Fixture()
        let runtime = try HostRuntime(configuration: .init(runtimeBase: fixture.base))
        let moved = fixture.base.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: runtime.root, to: moved)
        try FileManager.default.createSymbolicLink(at: runtime.root, withDestinationURL: moved)
        #expect(throws: (any Error).self) { try runtime.terminalDirectory(TerminalSessionID()) }
        runtime.removeAll()
        #expect(exists(runtime.root))
        #expect(exists(moved))
    }

    @Test func runtimeDeinitRemovesRoot() throws {
        let fixture = try Fixture()
        var runtime: HostRuntime? = try HostRuntime(configuration: .init(runtimeBase: fixture.base))
        let root = runtime!.root
        runtime = nil
        #expect(!exists(root))
    }

    @Test func hostCleansAtEndAndForgetWithoutRemovingOtherTerminal() async throws {
        let fixture = try Fixture()
        let host = LocalTerminalHost(configuration: .init(runtimeBase: fixture.base))
        let root = try #require(fixture.children().first)
        let one = try await host.create(launch(fixture.base))
        let two = try await host.create(launch(fixture.base))
        let oneDirectory = root.appendingPathComponent(one.id.rawValue.uuidString)
        let twoDirectory = root.appendingPathComponent(two.id.rawValue.uuidString)
        #expect(exists(oneDirectory))
        #expect(exists(twoDirectory))
        try await host.sendInput([13], to: one.id)
        try await ended(host, one.id)
        #expect(!exists(oneDirectory))
        #expect(exists(twoDirectory))
        try await host.forget(one.id)
        #expect(exists(twoDirectory))
        await host.shutdown()
        #expect(!exists(root))
    }

    @Test func evictionCleansOwnedDirectory() async throws {
        let fixture = try Fixture()
        let host = LocalTerminalHost(configuration: .init(runtimeBase: fixture.base))
        let root = try #require(fixture.children().first)
        var first: TerminalSessionID?
        for _ in 0..<101 {
            let session = try await host.create(launch(fixture.base, command: "exit 0"))
            try await ended(host, session.id)
            if first == nil {
                first = session.id
            }
        }
        #expect(await host.sessions().count == 100)
        #expect(!exists(root.appendingPathComponent(first!.rawValue.uuidString)))
        await host.shutdown()
    }

    @Test func runtimeFailureRejectsLaunchWithoutRecordOrChild() async throws {
        let fixture = try Fixture()
        let host = LocalTerminalHost(configuration: .init(runtimeBase: fixture.base.appendingPathComponent("missing")))
        let marker = fixture.base.appendingPathComponent("child-ran")
        await #expect(throws: TerminalHostError.self) {
            _ = try await host.create(launch(fixture.base, command: "touch child-ran"))
        }
        #expect(await host.sessions().isEmpty)
        #expect(!exists(marker))
        await host.shutdown()
    }

    @Test func oversizedIngressPathRejectsLaunchWithoutChildOrRuntimeLeak() async throws {
        let fixture = try Fixture()
        let base = fixture.base.appendingPathComponent(String(repeating: "x", count: 80))
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let host = LocalTerminalHost(configuration: .init(runtimeBase: base))
        await #expect(throws: TerminalHostError.self) {
            _ = try await host.create(launch(base, command: "touch child-ran"))
        }
        #expect(await host.sessions().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: base.path).isEmpty)
        await host.shutdown()
    }

    @Test func failedLaunchRemovesTerminalDirectory() async throws {
        let fixture = try Fixture()
        let host = LocalTerminalHost(configuration: .init(runtimeBase: fixture.base))
        let root = try #require(fixture.children().first)
        var spec = launch(fixture.base)
        spec.executable = "/nonexistent/synthetic"
        await #expect(throws: TerminalHostError.self) { _ = try await host.create(spec) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["b", "g", "permission.sock", "s", "zsh"])
        await host.shutdown()
    }

    @Test func shutdownIsIdempotentAndRejectsNewLaunches() async throws {
        let fixture = try Fixture()
        let host = LocalTerminalHost(configuration: .init(runtimeBase: fixture.base))
        let root = try #require(fixture.children().first)
        _ = try await host.create(launch(fixture.base))
        await host.shutdown()
        await host.shutdown()
        #expect(!exists(root))
        #expect(await host.sessions().isEmpty)
        await #expect(throws: TerminalHostError.self) { _ = try await host.create(launch(fixture.base)) }
    }

    @Test func integrationDefaultsOffAndDoesNotAlterShellEnvironment() async throws {
        let fixture = try Fixture()
        let config = HostConfiguration(runtimeBase: fixture.base)
        #expect(!config.shellIntegration)
        #expect(config.hookExecutable == nil)
        let host = LocalTerminalHost(configuration: config)
        var spec = launch(fixture.base, command: "printf '%s' \"$ZDOTDIR|$MUXHAVEN_HOOK|$MUXHAVEN_RUNTIME\"")
        spec.environment.merge(["ZDOTDIR": "synthetic zdotdir", "MUXHAVEN_HOOK": "", "MUXHAVEN_RUNTIME": ""]) { _, new in new }
        let session = try await host.create(spec)
        try await ended(host, session.id)
        #expect(try await host.preview(session.id, lines: 1) == ["synthetic zdotdir||"])
        await host.shutdown()
    }
}
#endif
