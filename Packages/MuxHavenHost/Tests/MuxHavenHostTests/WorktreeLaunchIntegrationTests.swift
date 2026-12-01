#if canImport(Darwin)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(HeavyTestWork(), .serialized, .timeLimit(.minutes(2)))
struct WorktreeLaunchIntegrationTests {
    @Test func realRPCCreationKeepsFileBranchAndPersistentTerminalIdentityIndependent() async throws {
        let f = try WorktreeIntegrationFixture()
        var receivers: [Task<Void,Never>] = []
        defer { for task in receivers { task.cancel() } }
        do {
            let source = f.files.a
            let one = f.files.root.appendingPathComponent("task 一 space"), two = f.files.root.appendingPathComponent("task\n二")
            let rootTerminal = try await f.client.create(spec(directory: source.path, label: "root"))
            receivers.append(try await consume(f.client, rootTerminal.id))
            let first = try await f.client.createWorktree(WorktreeCreation(sourceDirectory: source.path, destination: one.path, newBranch: "task-one", baseCommit: "HEAD"), operationID: UUID())
            let second = try await f.client.createWorktree(WorktreeCreation(sourceDirectory: source.path, destination: two.path, newBranch: "task-two", baseCommit: "HEAD"), operationID: UUID())
            let config = f.files.root.appendingPathComponent("owned config.jsonc")
            try Data("{}\n".utf8).write(to: config); try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
            let reference = OpenCodeConfigurationReference(name: "synthetic metadata only", path: config.path)
            var request = spec(directory: first.path, label: "one")
            // This labels an owned Python fixture; no provider process or adapter is exercised.
            request.harness = .opencode; request.openCodeConfiguration = reference
            let firstTerminal = try await f.client.create(request)
            let secondTerminal = try await f.client.create(spec(directory: second.path, label: "two"))
            receivers.append(try await consume(f.client, firstTerminal.id)); receivers.append(try await consume(f.client, secondTerminal.id))
            try await f.client.sendInput(Array("write:one\n".utf8), to: firstTerminal.id)
            try await f.client.sendInput(Array("write:two\n".utf8), to: secondTerminal.id)
            try await waitFor("MH_WRITTEN_one", terminal: firstTerminal.id, client: f.client)
            try await waitFor("MH_WRITTEN_two", terminal: secondTerminal.id, client: f.client)
            #expect(try String(contentsOf: source.appendingPathComponent("tracked.txt"), encoding: .utf8) == "base-a\n")
            #expect(try String(contentsOf: one.appendingPathComponent("tracked.txt"), encoding: .utf8) == "one\n")
            #expect(try String(contentsOf: two.appendingPathComponent("tracked.txt"), encoding: .utf8) == "two\n")
            let directories = [source,one,two]
            let repositories = try directories.map { try #require(RepositoryResolver.resolve(launchDirectory: $0)) }
            #expect(Set(repositories.map(\.commonDirectory)).count == 1)
            #expect(Set(repositories.map(\.gitDirectory)).count == 3)
            #expect(repositories.map { RepositoryResolver.readHead(gitDirectory: $0.gitDirectory) } == [.branch("fixture"),.branch("task-one"),.branch("task-two")])
            try f.files.git(["add", "--", "tracked.txt"], at: one)
            try f.files.git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "independent test commit"], at: one)
            let listed = try await f.client.worktrees(at: source.path)
            #expect(listed.first { $0.path == one.path }?.commit != listed.first { $0.path == source.path }?.commit)
            #expect(listed.first { $0.path == two.path }?.commit == listed.first { $0.path == source.path }?.commit)
            let group = GroupKey.repository(commonDirectory: repositories[0].commonDirectory.path)
            for terminal in [rootTerminal,firstTerminal,secondTerminal] { try await f.client.mutateMetadata(terminal.id, mutation: .group(group)) }
            let before = await f.client.sessions()
            let stored = try SessionStore(directory: f.storeDirectory, readOnly: true).page().map(\.terminal)
            #expect(stored.first { $0.id == firstTerminal.id }?.openCodeConfiguration == reference)
            #expect(stored.allSatisfy { $0.metadata?.group == group })
            await f.client.disconnect()
            let reconnected = RemoteTerminalHost(paths: f.paths)
            let after = await reconnected.sessions()
            #expect(Set(after.map(\.id)) == Set(before.map(\.id)))
            for terminal in before {
                let recovered = try #require(after.first { $0.id == terminal.id })
                #expect(recovered.process.isLive && recovered.recordID == terminal.recordID && recovered.createdAt == terminal.createdAt)
                #expect(recovered.workingDirectory == terminal.workingDirectory && recovered.metadata?.group == group)
            }
            #expect(after.first { $0.id == firstTerminal.id }?.harness == .opencode)
            #expect(after.first { $0.id == firstTerminal.id }?.openCodeConfiguration == reference)
            receivers.append(try await consume(reconnected, firstTerminal.id)); try await reconnected.takeControl(firstTerminal.id)
            try await reconnected.sendInput(Array("ping\n".utf8), to: firstTerminal.id)
            try await waitFor("MH_PONG_one", terminal: firstTerminal.id, client: reconnected)
            #expect(await reconnected.sessions().count == 3)
            await reconnected.disconnect()
        } catch { await f.close(); throw error }
        await f.close()
    }

    @Test func idleStopRefusesAStartedWorktreeMutationWithoutCancellingIt() async throws {
        let trace = TestStageTrace("WorktreeLaunchIntegrationTests.idleStopRefusesAStartedWorktreeMutationWithoutCancellingIt")
        trace.mark("fixture:git:begin")
        let files = try GitRepositoryFixture(), ready = files.root.appendingPathComponent("checkout-ready"), release = files.root.appendingPathComponent("checkout-release")
        trace.mark("fixture:git:completed")
        let script = try files.script("""
        import os,sys,time
        if 'worktree' in sys.argv and 'add' in sys.argv:
         open(\(String(reflecting: ready.path)),'w').close()
         while not os.path.exists(\(String(reflecting: release.path))): time.sleep(.005)
        os.execv('/usr/bin/git',['/usr/bin/git']+sys.argv[1:])
        """)
        trace.mark("fixture:wrapper:installed")
        let f = try WorktreeIntegrationFixture(files: files, executable: script), destination = files.root.appendingPathComponent("idle-owned")
        trace.mark("fixture:host:ready")
        let mutationBegan = ContinuousClock.now
        trace.mark("mutation:submitted")
        let mutation = Task { try await f.client.createWorktree(WorktreeCreation(sourceDirectory: files.a.path, destination: destination.path, newBranch: "idle-owned", baseCommit: "HEAD"), operationID: UUID()) }
        do {
            // Fixture-only budget: the wrapper must spawn through the Host's repository
            // runner and write the sentinel before this loop can observe it. Prior Tart
            // runs completed in <2s; a loaded VM exceeded 5s here while the underlying
            // 60s production mutation still finished successfully. This wait does not
            // constrain any product deadline.
            let until = ContinuousClock.now + .seconds(30)
            trace.mark("checkout-ready:wait-begin", "budget=.seconds(30)")
            while !FileManager.default.fileExists(atPath: ready.path), ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(5)) }
            trace.mark("checkout-ready:wait-ended", "exists=\(FileManager.default.fileExists(atPath: ready.path)) elapsed=\(mutationBegan.duration(to: .now))")
            trace.mark("checkout-release", "exists=\(FileManager.default.fileExists(atPath: release.path))")
            try #require(FileManager.default.fileExists(atPath: ready.path))
            trace.mark("checkout-ready:observed")
            var refused = false
            trace.mark("idle-stop:begin")
            do { try await f.client.stopIfIdle() }
            catch {
                refused = true
                trace.mark("idle-stop:threw", "error=\(String(reflecting: error))")
            }
            #expect(refused, "Idle stop interrupted an active Host-owned mutation")
            trace.mark("checkout-release:write:begin")
            try Data().write(to: release)
            trace.mark("checkout-release:written", "exists=\(FileManager.default.fileExists(atPath: release.path))")
            if refused {
                #expect(try await mutation.value.path == destination.path)
                #expect(try await f.client.worktrees(at: files.a.path).count == 2)
            } else {
                let result = await mutation.result
                reportMutation(result, trace)
            }
        } catch {
            trace.failure("test", error, observations: [
                "checkout-ready=\(FileManager.default.fileExists(atPath: ready.path))",
                "checkout-release=\(FileManager.default.fileExists(atPath: release.path))",
            ])
            try? Data().write(to: release)
            trace.mark("checkout-release:written-for-cleanup")
            trace.mark("mutation:await:begin", "elapsed=\(mutationBegan.duration(to: .now))")
            let result = await mutation.result
            reportMutation(result, trace)
            await f.close()
            throw error
        }
        trace.mark("test:completed")
        await f.close()
    }
    private func reportMutation(_ result: Result<GitWorktree, any Error>, _ trace: TestStageTrace) {
        switch result {
        case .success(let value):
            trace.mark("mutation:completed", "path=\(value.path)")
        case .failure(let error):
            trace.failure("mutation", error)
        }
    }

    private func spec(directory: String, label: String) -> TerminalLaunchSpec {
        var value = TerminalLaunchSpec(executable: "/usr/bin/python3", arguments: ["-u","-c", "import sys\nprint('MH_READY',flush=True)\nfor line in sys.stdin:\n line=line.strip()\n if line.startswith('write:'):\n  value=line.split(':',1)[1]\n  open('tracked.txt','w').write(value+'\\n')\n  print('MH_WRITTEN_'+value,flush=True)\n elif line=='ping': print('MH_PONG_\(label)',flush=True)"], environment: ["PATH":"/usr/bin:/bin"], workingDirectory: directory, title: "owned isolation \(label)", harness: .shell)
        value.shellIntegrationEnabled = false
        return value
    }
    private func consume(_ client: RemoteTerminalHost, _ id: TerminalSessionID) async throws -> Task<Void,Never> {
        let attachment = try await client.attach(id)
        return Task { for await _ in attachment.updates {} }
    }
    private func waitFor(_ marker: String, terminal: TerminalSessionID, client: RemoteTerminalHost) async throws {
        let until = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < until {
            if try await client.preview(terminal, lines: 10).contains(where: { $0.contains(marker) }) { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Controlled PTY did not publish its marker"); throw RepositoryProblem.timedOut
    }
}

private final class WorktreeIntegrationFixture: Sendable {
    let files: GitRepositoryFixture, storeDirectory: URL
    let local: LocalTerminalHost, host: PersistentTerminalHost
    let paths: HostServicePaths, server: HostRPCServer, client: RemoteTerminalHost
    init(files: GitRepositoryFixture? = nil, executable: URL = URL(fileURLWithPath: "/usr/bin/git")) throws {
        let files = try files ?? GitRepositoryFixture(); self.files = files
        storeDirectory = files.root.appendingPathComponent("store")
        local = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: URL(fileURLWithPath: "/private/tmp")), monitorSession: .shared, environment: files.environment, repositoryExecutable: executable)
        host = try PersistentTerminalHost(local: local, store: SessionStore(directory: storeDirectory))
        paths = try HostServicePaths(namespace: "test.worktree.integration." + UUID().uuidString, base: URL(fileURLWithPath: "/private/tmp"))
        server = HostRPCServer(host: host, paths: paths); try server.start()
        client = RemoteTerminalHost(paths: paths)
    }
    func close() async { await client.disconnect(); server.stop(); await host.shutdown(); try? FileManager.default.removeItem(at: paths.directory) }
}
#endif
