#if canImport(Darwin)
import Foundation
import Testing
import Darwin
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

/// Lock-guarded observations from explicit and emergency teardown. It records
/// only branch/resource counts, never a process or transcript.
private final class ShutdownProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var local: [Bool] = []
    private var broker: [Bool] = []
    private var registry: [(entries: Int, leases: Int)] = []

    func recordLocal(_ emergency: Bool) {
        lock.lock(); local.append(emergency); lock.unlock()
    }
    func recordBroker(_ emergency: Bool) {
        lock.lock(); broker.append(emergency); lock.unlock()
    }
    func recordRegistry(_ entries: Int, _ leases: Int) {
        lock.lock(); registry.append((entries, leases)); lock.unlock()
    }
    func localEmergencies() -> [Bool] { lock.withLock { local } }
    func brokerEmergencies() -> [Bool] { lock.withLock { broker } }
    func registryCounts() -> [(entries: Int, leases: Int)] { lock.withLock { registry } }
    func hasAll(local: Int, broker: Int, registry: Int) -> Bool {
        lock.withLock { self.local.count >= local && self.broker.count >= broker
            && self.registry.count >= registry }
    }
}

private final class CompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func fire() { lock.lock(); fired = true; lock.unlock() }
    var isFired: Bool { lock.withLock { fired } }
}

/// Deterministic, bounded barrier for the held registry-cleanup boundary. It
/// stores no continuation: a missed release times out instead of hanging a test.
private actor ShutdownGate {
    private var entered = false
    private var released = false

    func arriveAndWait() async {
        entered = true
        let deadline = ContinuousClock.now + .seconds(10)
        while !released, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
        }
    }

    func waitUntilEntered() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !entered, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(5)) } catch { return false }
        }
        return entered
    }

    func release() { released = true }
}

/// Cancellation-insensitive, time-bounded handoff used to prove the deinit
/// emergency branch observes an actually successful late start. Cancelling the
/// startup task must not release this gate; the test always releases it.
private actor HandoffGate {
    private var entered = false
    private var released = false

    func arriveAndWait() async {
        entered = true
        let deadline = ContinuousClock.now + .seconds(10)
        while !released, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(5)) }
            catch { await Task.yield() }
        }
    }

    func waitUntilEntered(timeout: Duration = .seconds(10)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !entered, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(5)) }
            catch { return false }
        }
        return entered
    }

    func release() { released = true }
}

/// Synchronous, cancellation-insensitive capture hold used by the injected
/// `captureOpenCodeService`. It blocks only the existing detached capture
/// worker, never MainActor or a cooperative task.
private final class CaptureGate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var entered = false
    private var released = false

    func enterAndWait() {
        lock.lock(); entered = true; lock.unlock()
        _ = semaphore.wait(timeout: .now() + .seconds(15))
    }

    func release() {
        lock.lock()
        if !released { released = true; semaphore.signal() }
        lock.unlock()
    }

    var hasEntered: Bool { lock.withLock { entered } }
}

private func pidFromFile(_ url: URL) -> pid_t? {
    guard let raw = try? String(contentsOf: url, encoding: .utf8),
          let value = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
    return value
}

/// Owned test client. It runs as the controlled terminal process (the verified
/// PTY owner) and performs the real Unix acquire protocol without creating a
/// provider or personal-Host session. The second half waits for the test's
/// disconnect trigger and then closes the socket while authorization is held.
private let runtimeBrokerClientSource = #"""
import sys, os, json, socket, struct, uuid, time
from urllib.parse import unquote, urlparse

sock_path, root, terminal, bridge, trigger, pid_file = sys.argv[1:7]
with open(pid_file, 'w') as handle:
    handle.write(str(os.getpid()))
os.chmod(pid_file, 0o600)
term_dir = os.path.join(root, terminal)
exec_path = os.path.join(term_dir, 'opencode-exec-' + bridge + '.json')
deadline = time.time() + 10
while not os.path.exists(exec_path):
    if time.time() > deadline:
        sys.exit(9)
    time.sleep(0.01)
with open(os.path.join(term_dir, 'opencode-service-auth.json')) as handle:
    auth = json.load(handle)
with open(exec_path) as handle:
    execution = json.load(handle)
body = {
    'hostGeneration': auth['hostGeneration'],
    'launch': {'terminalID': terminal, 'bridgeID': bridge},
    'authorization': auth['token'],
    'executablePath': unquote(urlparse(execution['executable']).path),
    'reportedVersion': execution['version'],
    'workingDirectory': root,
    'environment': {},
}
data = json.dumps({'revision': 1, 'id': str(uuid.uuid4()), 'type': 'acquire', 'body': body}).encode()
client = socket.socket(socket.AF_UNIX)
client.connect(sock_path)
client.sendall(struct.pack('>I', len(data)) + data)
deadline = time.time() + 20
while not os.path.exists(trigger):
    if time.time() > deadline:
        break
    time.sleep(0.01)
client.close()
"""#

private func servicePID(_ fixture: OpenCodeServiceFixture) throws -> pid_t? {
    let line = try fixture.events().first { $0.hasPrefix("pid:") }
    guard let line else { return nil }
    return pid_t(line.dropFirst("pid:".count))
}

private func tuiPID(_ fixture: OpenCodeServiceFixture) throws -> pid_t? {
    let line = try fixture.events().first { $0.hasPrefix("tui-pid:") }
    guard let line, let raw = line.dropFirst("tui-pid:".count).split(separator: "|").first else {
        return nil
    }
    return pid_t(raw)
}

/// Owner-independent process/exit observation. It never signals or reaps the
/// borrowed child; the test still waits for the exact PID to disappear.
private func observeExit(_ pid: pid_t) throws -> OpenCodeServiceChildObservation {
    try OpenCodeServiceChildObservation(pid: pid)
}

private func processAlive(_ pid: pid_t) -> Bool {
    if kill(pid, 0) == 0 { return true }
    return errno != ESRCH
}

/// Joins every registered child observation without using a cancellable sleep.
/// A cancelled test task still performs the bounded join or retains the actual
/// observation objects instead of deleting their fixture root early.
private func joinChildren(_ children: [OpenCodeServiceChildObservation],
                          timeout: Duration = .seconds(10)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if children.allSatisfy({ $0.hasExited }) { return true }
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) {
                continuation.resume()
            }
        }
    }
    return children.allSatisfy { $0.hasExited }
}

/// Joins registered shutdown callers by their owner-independent completion
/// flags first, then awaits the actual tasks. The flag wait is bounded and does
/// not bail out when the test task is cancelled.
private func joinCallers(_ callers: [(task: Task<Void, Never>, done: CompletionFlag)],
                         timeout: Duration = .seconds(10)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if callers.allSatisfy({ $0.done.isFired }) { break }
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) {
                continuation.resume()
            }
        }
    }
    guard callers.allSatisfy({ $0.done.isFired }) else { return false }
    for caller in callers { await caller.task.value }
    return true
}

/// Failure-only retention for a Local owner whose created child could not be
/// positively joined. Keeping the owner alive prevents deinit from substituting
/// emergency teardown for actual child-completion evidence.
private final class LocalOwnerRetention: @unchecked Sendable {
    static let shared = LocalOwnerRetention()
    private let lock = NSLock()
    private var owners: [LocalTerminalHost] = []

    func retain(_ owner: LocalTerminalHost) {
        lock.lock(); owners.append(owner); lock.unlock()
    }
}

/// Joins the exact child owned by a successfully created Local terminal before
/// the test releases Local's handles. The local test seam submits a real
/// termination and waits for owner-observed completion. A missing observation or
/// an unresolved owner retains the actual owner and fixture instead of treating
/// an empty child list as success.
private func positivelyJoinCreatedChild(
    _ host: LocalTerminalHost,
    createdID: TerminalSessionID?,
    fixture: OpenCodeServiceFixture,
    child: OpenCodeServiceChildObservation?
) async -> Bool {
    var ownerWasPresent = false
    if let createdID, (try? await host.liveSessionForTesting(createdID)) != nil {
        ownerWasPresent = true
        let unresolved = await host.terminateAndJoinOwnedChildrenForTesting()
        if !unresolved.isEmpty {
            fixture.retainForUnresolvedOwnership(children: [child].compactMap { $0 })
            LocalOwnerRetention.shared.retain(host)
            return false
        }
    }
    if let child {
        let joined = await joinChildren([child], timeout: .seconds(2))
        if joined { return true }
        fixture.retainForUnresolvedOwnership(children: [child])
        LocalOwnerRetention.shared.retain(host)
        return false
    }
    if ownerWasPresent { return true }
    // No successful Host-created terminal and no child observation: absence is
    // unresolved, not cleanup evidence.
    fixture.retainForUnresolvedOwnership()
    LocalOwnerRetention.shared.retain(host)
    return false
}

private func waitUntil(timeout: Duration = .seconds(10),
                       _ condition: @escaping @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        do { try await Task.sleep(for: .milliseconds(20)) }
        catch { return false }
    }
    return await condition()
}

@Suite(.serialized, .timeLimit(.minutes(2)))
struct HostShutdownLifecycleTests {
    @Test func explicitShutdownThenReleaseDoesNotRestartEmptyOwners() async throws {
        let probe = ShutdownProbe()
        var host: LocalTerminalHost? = LocalTerminalHost()
        await host!.setDeinitHandoffProbeForTesting { probe.recordLocal($0) }
        var registry = await host!.openCodeServicesForTesting()
        var broker = await host!.openCodeBrokerForTesting()
        var brokerHandle = broker
        #expect(registry != nil && broker != nil)
        await registry?.setDeinitHandoffProbeForTesting { entries, leases in
            probe.recordRegistry(entries, leases)
        }
        broker?.setDeinitHandoffProbeForTesting { probe.recordBroker($0) }
        registry = nil
        broker = nil

        await host!.shutdown()
        #expect(brokerHandle?.isStoppedForTesting() == true)
        host = nil
        brokerHandle = nil
        let observed = await waitUntil {
            probe.hasAll(local: 1, broker: 1, registry: 1)
        }
        #expect(observed)
        #expect(probe.localEmergencies() == [false])
        #expect(probe.brokerEmergencies() == [false])
        #expect(probe.registryCounts().allSatisfy { $0.entries == 0 && $0.leases == 0 })
    }

    @Test func explicitShutdownOfPopulatedRegistryThenReleaseDoesNotRestart() async throws {
        let fixture = try OpenCodeServiceFixture.make()
        let host = UUID()
        var registry: OpenCodeServiceRegistry? = OpenCodeServiceRegistry(hostGeneration: host)
        let probe = ShutdownProbe()
        await registry!.setDeinitHandoffProbeForTesting { entries, leases in
            probe.recordRegistry(entries, leases)
        }
        do {
            let snapshot = try fixture.snapshot()
            let acquire = OpenCodeServiceAcquire(
                hostGeneration: host,
                launch: .init(terminalID: TerminalSessionID(), bridgeID: UUID()),
                authorization: UUID(),
                executablePath: snapshot.runtime.executable.path,
                reportedVersion: snapshot.key.version,
                workingDirectory: snapshot.workingDirectory,
                environment: snapshot.serverEnvironment)
            let ticket = try await registry!.reserve(
                requestID: UUID(), acquire: acquire, snapshot: snapshot, at: .now)
            _ = try await registry!.awaitReady(ticket)
            let pidPresent = await waitUntil(timeout: .seconds(5)) {
                (try? servicePID(fixture)) != nil
            }
            #expect(pidPresent)
            let pid = try #require(try servicePID(fixture))
            await registry!.shutdown()
            #expect(!processAlive(pid))
            registry = nil
            let observed = await waitUntil {
                probe.registryCounts().contains { $0.entries == 0 && $0.leases == 0 }
            }
            #expect(observed)
        } catch {
            await registry?.shutdown()
            registry = nil
            throw error
        }
    }

    @Test func explicitShutdownOfPopulatedLocalThenReleaseDoesNotRestart() async throws {
        let fixture = try OpenCodeServiceFixture.make()
        var env = fixture.environment
        env.removeValue(forKey: "OPENCODE_CLI_CONFIG_CONTENT")
        env["PATH"] = fixture.root.path + ":/usr/bin:/bin"
        env["FAKE_TUI_WAIT"] = "1"
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let probe = ShutdownProbe()
        var host: LocalTerminalHost? = LocalTerminalHost(
            configuration: .init(
                hookExecutable: root.appendingPathComponent(".build/debug/muxhaven-hook"),
                runtimeBase: URL(fileURLWithPath: "/tmp")),
            monitorSession: .shared, environment: env,
            captureOpenCodeService: { [base = fixture.root] runtime, environment, workingDirectory in
                try .capture(runtime: runtime, environment: environment,
                             workingDirectory: workingDirectory, until: .now + .seconds(2),
                             systemDirectory: base.appendingPathComponent("system"),
                             preferenceSources: [])
            })
        var serviceExit: OpenCodeServiceChildObservation?
        var tuiExit: OpenCodeServiceChildObservation?
        do {
            await host!.setDeinitHandoffProbeForTesting { probe.recordLocal($0) }
            var broker = await host!.openCodeBrokerForTesting()
            #expect(broker != nil)
            broker?.setDeinitHandoffProbeForTesting { probe.recordBroker($0) }
            let registryHandle = await host!.openCodeServicesForTesting()
            #expect(registryHandle != nil)

            var spec = TerminalLaunchSpec(
                executable: "/bin/zsh", workingDirectory: fixture.root.path,
                title: "shutdown fixture", harness: .opencode,
                startup: .init(harness: .opencode))
            spec.directHarnessStartup = true
            let session = try await host!.create(spec)
            let leased = await waitUntil {
                guard let registryHandle else { return false }
                return await registryHandle.hasLeaseForTesting(terminalID: session.id)
            }
            #expect(leased)
            let pidPresent = await waitUntil(timeout: .seconds(5)) {
                (try? servicePID(fixture)) != nil
            }
            #expect(pidPresent)
            let pid = try #require(try servicePID(fixture))
            serviceExit = try observeExit(pid)
            let tuiPresent = await waitUntil(timeout: .seconds(5)) {
                (try? tuiPID(fixture)) != nil
            }
            #expect(tuiPresent)
            let tui = try #require(try tuiPID(fixture))
            tuiExit = try observeExit(tui)
            broker = nil

            await host!.shutdown()
            let children = [serviceExit, tuiExit].compactMap { $0 }
            let joined = await joinChildren(children)
            guard joined, children.count == 2 else {
                fixture.retainForUnresolvedOwnership(children: children)
                Issue.record("Local shutdown did not eventually join its service and TUI children; retained \(fixture.root.path)")
                return
            }
            #expect(!processAlive(pid))
            #expect(!processAlive(tui))
            #expect(try fixture.events().contains("eof"))
            host = nil
            let observed = await waitUntil {
                probe.hasAll(local: 1, broker: 1, registry: 0)
            }
            #expect(observed)
            #expect(probe.localEmergencies() == [false])
            #expect(probe.brokerEmergencies() == [false])
        } catch {
            await host?.shutdown()
            let children = [serviceExit, tuiExit].compactMap { $0 }
            let joined = children.count == 2 ? await joinChildren(children) : false
            if !joined {
                fixture.retainForUnresolvedOwnership(children: children)
                Issue.record("Local shutdown cleanup was inconclusive; retained the fixture and \(children.count) child observation(s)")
            }
            throw error
        }
    }

    @Test func concurrentAndCancelledShutdownCallersJoinTheOwnedChild() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "ignore-eof")
        var env = fixture.environment
        env.removeValue(forKey: "OPENCODE_CLI_CONFIG_CONTENT")
        env["PATH"] = fixture.root.path + ":/usr/bin:/bin"
        env["FAKE_TUI_WAIT"] = "1"
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let host = LocalTerminalHost(
            configuration: .init(
                hookExecutable: root.appendingPathComponent(".build/debug/muxhaven-hook"),
                runtimeBase: URL(fileURLWithPath: "/tmp")),
            monitorSession: .shared, environment: env,
            captureOpenCodeService: { [base = fixture.root] runtime, environment, workingDirectory in
                try .capture(runtime: runtime, environment: environment,
                             workingDirectory: workingDirectory, until: .now + .seconds(2),
                             systemDirectory: base.appendingPathComponent("system"),
                             preferenceSources: [])
            })
        let firstDone = CompletionFlag()
        let secondDone = CompletionFlag()
        let thirdDone = CompletionFlag()
        var first: Task<Void, Never>?
        var second: Task<Void, Never>?
        var third: Task<Void, Never>?
        var serviceExit: OpenCodeServiceChildObservation?
        var tuiExit: OpenCodeServiceChildObservation?
        do {
            var spec = TerminalLaunchSpec(
                executable: "/bin/zsh", workingDirectory: fixture.root.path,
                title: "shutdown fixture", harness: .opencode,
                startup: .init(harness: .opencode))
            spec.directHarnessStartup = true
            let session = try await host.create(spec)
            let registry = try #require(await host.openCodeServicesForTesting())
            let leased = await waitUntil {
                await registry.hasLeaseForTesting(terminalID: session.id)
            }
            #expect(leased)
            let pidPresent = await waitUntil(timeout: .seconds(5)) {
                (try? servicePID(fixture)) != nil
            }
            #expect(pidPresent)
            let pid = try #require(try servicePID(fixture))
            serviceExit = try observeExit(pid)
            let tuiPresent = await waitUntil(timeout: .seconds(5)) {
                (try? tuiPID(fixture)) != nil
            }
            #expect(tuiPresent)
            let tui = try #require(try tuiPID(fixture))
            tuiExit = try observeExit(tui)

            let firstTask = Task { await host.shutdown(); firstDone.fire() }
            first = firstTask
            let secondTask = Task { await host.shutdown(); secondDone.fire() }
            second = secondTask
            let thirdTask = Task { await host.shutdown(); thirdDone.fire() }
            third = thirdTask
            thirdTask.cancel()

            let entered = await waitUntil(timeout: .seconds(5)) {
                await host.shutdownAttemptCountForTesting() >= 3
            }
            #expect(entered)
            #expect(processAlive(pid))
            #expect(!secondDone.isFired)
            #expect(!thirdDone.isFired)

            let children = [serviceExit, tuiExit].compactMap { $0 }
            let gone = await joinChildren(children)
            #expect(gone)
            let callersJoined = await joinCallers(
                [(firstTask, firstDone), (secondTask, secondDone), (thirdTask, thirdDone)])
            #expect(callersJoined)
            #expect(secondDone.isFired)
            #expect(thirdDone.isFired)
            guard gone, callersJoined else {
                fixture.retainForUnresolvedOwnership(
                    children: children, tasks: [firstTask, secondTask, thirdTask])
                Issue.record("Shutdown callers or children did not complete; retained \(fixture.root.path)")
                return
            }
            let eventsAtCompletion = try fixture.events()
            // A completed explicit shutdown is the same operation for later
            // callers; it must not schedule another emergency cleanup.
            await host.shutdown()
            #expect(try fixture.events() == eventsAtCompletion)
            #expect(try fixture.events().contains("eof"))
        } catch {
            first?.cancel(); second?.cancel(); third?.cancel()
            _ = await first?.result
            _ = await second?.result
            _ = await third?.result
            await host.shutdown()
            let children = [serviceExit, tuiExit].compactMap { $0 }
            let callers = [first, second, third].compactMap { $0 }
            let childrenJoined = children.count == 2 ? await joinChildren(children) : false
            let knownCallers: [(task: Task<Void, Never>, done: CompletionFlag)] = [
                first.map { ($0, firstDone) },
                second.map { ($0, secondDone) },
                third.map { ($0, thirdDone) },
            ].compactMap { $0 }
            let callersJoined = await joinCallers(knownCallers)
            if !childrenJoined || !callersJoined {
                fixture.retainForUnresolvedOwnership(children: children, tasks: callers)
                Issue.record("Shutdown cleanup was inconclusive; retained the fixture and its live handles")
            }
            throw error
        }
    }

    @Test func concurrentShutdownCallersJoinHeldRegistryBoundary() async throws {
        let host = LocalTerminalHost()
        let gate = ShutdownGate()
        let registry = try #require(await host.openCodeServicesForTesting())
        await registry.setShutdownBarrierForTesting {
            await gate.arriveAndWait()
        }
        let secondDone = CompletionFlag()
        let thirdDone = CompletionFlag()
        let first = Task { await host.shutdown() }
        let second = Task { await host.shutdown(); secondDone.fire() }
        let third = Task { await host.shutdown(); thirdDone.fire() }
        third.cancel()
        guard await gate.waitUntilEntered() else {
            await gate.release()
            await first.value; await second.value; await third.value
            Issue.record("registry shutdown boundary was not entered")
            return
        }
        let entered = await waitUntil(timeout: .seconds(5)) {
            await host.shutdownAttemptCountForTesting() >= 3
        }
        #expect(entered)
        #expect(!secondDone.isFired)
        #expect(!thirdDone.isFired)
        await gate.release()
        await first.value
        await second.value
        await third.value
        #expect(secondDone.isFired)
        #expect(thirdDone.isFired)
    }

    @Test func runtimeRemovalWaitsForDisconnectedBrokerAuthorization() async throws {
        let fixture = try OpenCodeServiceFixture.make()
        let snapshot = try fixture.snapshot()
        let gate = CaptureGate()
        let host = LocalTerminalHost(
            configuration: .init(runtimeBase: URL(fileURLWithPath: "/private/tmp", isDirectory: true)),
            monitorSession: .shared,
            environment: ["HOME": fixture.root.path, "PATH": "/usr/bin:/bin"],
            captureOpenCodeService: { _, _, _ in
                gate.enterAndWait()
                return snapshot
            })
        let firstDone = CompletionFlag(), secondDone = CompletionFlag(), thirdDone = CompletionFlag()
        var first: Task<Void, Never>?
        var second: Task<Void, Never>?
        var third: Task<Void, Never>?
        var child: OpenCodeServiceChildObservation?
        var createdID: TerminalSessionID?
        var runtimeRoot: URL?
        do {
            let statusSocket = try #require(await host.statusIngressSocketForTesting())
            let root = statusSocket.deletingLastPathComponent()
            runtimeRoot = root
            let serviceSocket = root.appendingPathComponent("g")
            let broker = try #require(await host.openCodeBrokerForTesting())
            let removed = CompletionFlag()
            await broker.setPeerRemovalProbeForTesting { removed.fire() }

            let id = TerminalSessionID(), bridge = UUID()
            let script = fixture.root.appendingPathComponent("broker-client.py")
            try Data(runtimeBrokerClientSource.utf8).write(to: script)
            let pidURL = fixture.root.appendingPathComponent("broker-client-pid")
            let trigger = fixture.root.appendingPathComponent("broker-client-disconnect")
            var spec = TerminalLaunchSpec(
                executable: "/usr/bin/python3",
                arguments: [script.path, serviceSocket.path, root.path,
                            id.rawValue.uuidString, bridge.uuidString, trigger.path, pidURL.path],
                workingDirectory: fixture.root.path, title: "broker client", harness: .shell)
            spec.shellIntegrationEnabled = false
            _ = try await host.create(spec, id: id)
            createdID = id
            let terminalDirectory = root.appendingPathComponent(id.rawValue.uuidString)
            let directory = try IngressDirectory(terminalDirectory, create: false)
            try directory.writePrivateFile(
                OpenCodeExecution.file(runtime: snapshot.runtime, bridge: bridge, directory: terminalDirectory),
                until: .now + .seconds(1))

            #expect(await waitUntil { gate.hasEntered })
            let pidObserved = await waitUntil { pidFromFile(pidURL) != nil }
            #expect(pidObserved)
            let pid = try #require(pidFromFile(pidURL))
            child = try OpenCodeServiceChildObservation(pid: pid)

            try Data().write(to: trigger)
            // The controlled client closes its own socket and exits. Its actual
            // EOF is processed while the capture gate still owns the request.
            #expect(await waitUntil { removed.isFired })
            let observedChild = try #require(child)
            let childCompletedWhileHeld = await joinChildren([observedChild])
            #expect(childCompletedWhileHeld)
            // The B.4 ordering witness needs positive completion, not a warning.
            // If the controlled child is unjoined, do not start shutdown or release
            // the runtime path. Release the held capture and use the existing Local
            // cleanup seam; unresolved completion retains the actual owner,
            // fixture and child observation instead of dropping them.
            guard childCompletedWhileHeld else {
                gate.release()
                _ = await positivelyJoinCreatedChild(
                    host, createdID: createdID, fixture: fixture, child: observedChild)
                return
            }
            #expect(await broker.trackedRequestCountForTesting() > 0)
            // The shutdown-owned runtime root and broker socket remain until the
            // held request and Local teardown complete. The terminal directory
            // may already be cleaned by Local's ordinary process-end handling;
            // the runtime-root deletion is the shutdown boundary under test.
            #expect(FileManager.default.fileExists(atPath: root.path))
            #expect(FileManager.default.fileExists(atPath: serviceSocket.path))

            let firstTask = Task { await host.shutdown(); firstDone.fire() }
            first = firstTask
            let secondTask = Task { await host.shutdown(); secondDone.fire() }
            second = secondTask
            let thirdTask = Task { await host.shutdown(); thirdDone.fire() }
            third = thirdTask
            thirdTask.cancel()
            #expect(await waitUntil { await host.shutdownAttemptCountForTesting() >= 3 })
            let anyCompletedWhileHeld = await waitUntil(timeout: .seconds(1)) {
                firstDone.isFired || secondDone.isFired || thirdDone.isFired
            }
            #expect(!anyCompletedWhileHeld)
            #expect(FileManager.default.fileExists(atPath: root.path))

            gate.release()
            let callers = [(firstTask, firstDone), (secondTask, secondDone), (thirdTask, thirdDone)]
            let callersJoined = await joinCallers(callers)
            #expect(callersJoined)
            guard callersJoined else {
                fixture.retainForUnresolvedOwnership(
                    children: [child].compactMap { $0 },
                    tasks: [firstTask, secondTask, thirdTask])
                LocalOwnerRetention.shared.retain(host)
                Issue.record("Broker shutdown callers did not join the disconnected authorization; retained \(fixture.root.path)")
                return
            }
            #expect(secondDone.isFired && thirdDone.isFired)
            #expect(!FileManager.default.fileExists(atPath: root.path))
            #expect(childCompletedWhileHeld)
        } catch {
            gate.release()
            let callers: [(task: Task<Void, Never>, done: CompletionFlag)] = [
                first.map { ($0, firstDone) },
                second.map { ($0, secondDone) },
                third.map { ($0, thirdDone) },
            ].compactMap { $0 }
            let callersJoined = await joinCallers(callers)
            if !callersJoined {
                fixture.retainForUnresolvedOwnership(
                    children: [child].compactMap { $0 },
                    tasks: callers.map(\.task))
                LocalOwnerRetention.shared.retain(host)
            }
            let childJoined = await positivelyJoinCreatedChild(
                host, createdID: createdID, fixture: fixture, child: child)
            if childJoined, callersJoined {
                await host.shutdown()
                if let runtimeRoot {
                    #expect(!FileManager.default.fileExists(atPath: runtimeRoot.path))
                }
            } else {
                Issue.record("Local runtime-removal cleanup was inconclusive; retained the owner, fixture, runtime path and actual handles")
            }
            throw error
        }
    }

    /// Targeted witness for the integration test's pre-observation failure gap:
    /// the Host has created its controlled client but no child observation exists
    /// yet. Cleanup must use the owning Local seam or retain the owner; an empty
    /// observation list is never success evidence.
    @Test func preObservationSetupFailureStillJoinsOwnedChild() async throws {
        let fixture = try OpenCodeServiceFixture.make()
        let snapshot = try fixture.snapshot()
        let host = LocalTerminalHost(
            configuration: .init(runtimeBase: URL(fileURLWithPath: "/private/tmp", isDirectory: true)),
            monitorSession: .shared,
            environment: ["HOME": fixture.root.path, "PATH": "/usr/bin:/bin"],
            captureOpenCodeService: { _, _, _ in snapshot })
        let id = TerminalSessionID(), bridge = UUID()
        var createdID: TerminalSessionID?
        var runtimeRoot: URL?
        var observedPID: pid_t?
        do {
            let statusSocket = try #require(await host.statusIngressSocketForTesting())
            let root = statusSocket.deletingLastPathComponent()
            runtimeRoot = root
            let serviceSocket = root.appendingPathComponent("g")
            let script = fixture.root.appendingPathComponent("broker-client.py")
            try Data(runtimeBrokerClientSource.utf8).write(to: script)
            let pidURL = fixture.root.appendingPathComponent("broker-client-pid")
            let trigger = fixture.root.appendingPathComponent("broker-client-disconnect")
            var spec = TerminalLaunchSpec(
                executable: "/usr/bin/python3",
                arguments: [script.path, serviceSocket.path, root.path,
                            id.rawValue.uuidString, bridge.uuidString, trigger.path, pidURL.path],
                workingDirectory: fixture.root.path, title: "broker client", harness: .shell)
            spec.shellIntegrationEnabled = false
            _ = try await host.create(spec, id: id)
            createdID = id
            #expect(await waitUntil { pidFromFile(pidURL) != nil })
            guard let pid = pidFromFile(pidURL) else {
                Issue.record("controlled broker client did not publish its PID")
                throw OpenCodeServiceError.unavailable
            }
            observedPID = pid

            // The real gap: this setup failure happens after the Host created the
            // terminal but before any OpenCodeServiceChildObservation exists.
            _ = try IngressDirectory(
                root.appendingPathComponent("missing-\(UUID().uuidString)", isDirectory: true),
                create: false)
            Issue.record("expected the pre-observation setup failure to throw")
        } catch {
            let childJoined = await positivelyJoinCreatedChild(
                host, createdID: createdID, fixture: fixture, child: nil)
            if childJoined {
                await host.shutdown()
                if let runtimeRoot {
                    #expect(!FileManager.default.fileExists(atPath: runtimeRoot.path))
                }
                if let observedPID { #expect(!processAlive(observedPID)) }
            } else {
                Issue.record("Pre-observation cleanup did not positively join the created child; retained the owner and fixture")
            }
            return
        }
    }

    @Test func persistentShutdownJoinsHeldFinalizationWriterBeforeReturn() async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("persistent-writer-" + UUID().uuidString,
                                    isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let store = try SessionStore(directory: root.appendingPathComponent("Catalogue"),
                                     managed: false)
        let local = LocalTerminalHost(configuration: HostConfiguration(
            runtimeBase: URL(fileURLWithPath: "/private/tmp")))
        let host = try PersistentTerminalHost(
            local: local, store: store, generation: UUID())
        let gate = ShutdownGate()
        await host.setManagedFinalizationWriteBarrierForTesting {
            await gate.arriveAndWait()
        }
        do {
            var spec = TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "exit 0"],
                workingDirectory: root.path, title: "writer", harness: .shell)
            spec.shellIntegrationEnabled = false
            let created = try await host.create(spec)
            #expect(await gate.waitUntilEntered())

            let shutdownEntered = CompletionFlag()
            await host.setShutdownBarrierForTesting { shutdownEntered.fire() }
            let done = CompletionFlag()
            let shutdown = Task { await host.shutdown(); done.fire() }
            #expect(await waitUntil { shutdownEntered.isFired })
            #expect(!done.isFired)

            await gate.release()
            await shutdown.value
            #expect(done.isFired)
            // The already-received finalization writer committed its catalogue
            // fact inside the shutdown operation, not after it returned.
            let record = try #require(try store.record(terminalID: created.id))
            #expect(record.terminal.process.isLive == false)
        } catch {
            await gate.release()
            await host.shutdown()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        try? FileManager.default.removeItem(at: root)
    }

    /// Local shutdown releases its terminal owners; this test requires the
    /// controlled TUI child to complete eventually before the fixture root may
    /// be deleted. It does not assert synchronous child completion at
    /// `LocalTerminalHost.shutdown()` return.
    @Test func localShutdownEventuallyEndsControlledTUIChild() async throws {
        let fixture = try OpenCodeServiceFixture.make()
        var env = fixture.environment
        env.removeValue(forKey: "OPENCODE_CLI_CONFIG_CONTENT")
        env["FAKE_TUI_WAIT"] = "1"
        var host: LocalTerminalHost? = LocalTerminalHost(
            configuration: .init(runtimeBase: URL(fileURLWithPath: "/tmp")),
            monitorSession: .shared, environment: env)
        var exit: OpenCodeServiceChildObservation?
        do {
            let spec = TerminalLaunchSpec(
                executable: fixture.executable.path, arguments: ["--server"],
                workingDirectory: fixture.root.path, title: "tui child",
                harness: .shell)
            _ = try await host!.create(spec)
            let spawned = await waitUntil(timeout: .seconds(5)) {
                (try? tuiPID(fixture)) != nil
            }
            #expect(spawned)
            let pid = try #require(try tuiPID(fixture))
            exit = try observeExit(pid)
            await host!.shutdown()
            let joined = await joinChildren([try #require(exit)])
            guard joined else {
                fixture.retainForUnresolvedOwnership(children: [try #require(exit)])
                Issue.record("Local shutdown did not eventually join the TUI child; retained \(fixture.root.path)")
                return
            }
            host = nil
        } catch {
            await host?.shutdown()
            if let exit {
                let joined = await joinChildren([exit])
                if !joined {
                    fixture.retainForUnresolvedOwnership(children: [exit])
                    Issue.record("TUI child cleanup was inconclusive; retained the fixture and observation")
                }
            } else {
                fixture.retainForUnresolvedOwnership()
                Issue.record("TUI child observation was unavailable; retained the fixture root")
            }
            throw error
        }
    }

    @Test func abandonedReadyRegistryClosesItsOwnedChild() async throws {
        let fixture = try OpenCodeServiceFixture.make()
        let host = UUID()
        var registry: OpenCodeServiceRegistry? = OpenCodeServiceRegistry(hostGeneration: host)
        let probe = CompletionFlag()
        var exit: OpenCodeServiceChildObservation?
        var abandoned = false
        do {
            await registry!.setDeinitHandoffProbeForTesting { entries, leases in
                if entries == 1 && leases == 1 { probe.fire() }
            }
            let snapshot = try fixture.snapshot()
            let acquire = OpenCodeServiceAcquire(
                hostGeneration: host,
                launch: .init(terminalID: TerminalSessionID(), bridgeID: UUID()),
                authorization: UUID(),
                executablePath: snapshot.runtime.executable.path,
                reportedVersion: snapshot.key.version,
                workingDirectory: snapshot.workingDirectory,
                environment: snapshot.serverEnvironment)
            let ticket = try await registry!.reserve(
                requestID: UUID(), acquire: acquire, snapshot: snapshot, at: .now)
            _ = try await registry!.awaitReady(ticket)
            let pid = try #require(try servicePID(fixture))
            exit = try observeExit(pid)
            registry = nil
            abandoned = true
            let observed = await waitUntil { probe.isFired }
            #expect(observed)
            let gone = await joinChildren([try #require(exit)])
            guard gone else {
                fixture.retainForUnresolvedOwnership(children: [try #require(exit)])
                Issue.record("Ready abandonment did not eventually join its child; retained \(fixture.root.path)")
                return
            }
            #expect(try fixture.events().contains("eof"))
        } catch {
            if !abandoned {
                // Before intentional abandonment the registry still owns the
                // service; use its ordinary joined shutdown rather than
                // starting an emergency handoff by dropping the last handle.
                await registry?.shutdown()
            }
            registry = nil
            let children = [exit].compactMap { $0 }
            let joined = children.count == 1 ? await joinChildren(children) : false
            if !joined {
                fixture.retainForUnresolvedOwnership(children: children)
                Issue.record("Ready registry cleanup was inconclusive; retained the fixture and its observation")
            }
            throw error
        }
    }

    @Test func abandonedPendingRegistryStartCleansTheLateChild() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "ready")
        let host = UUID()
        var registry: OpenCodeServiceRegistry? = OpenCodeServiceRegistry(hostGeneration: host)
        let probe = CompletionFlag()
        let success = CompletionFlag()
        let handoff = HandoffGate()
        var exit: OpenCodeServiceChildObservation?
        var abandoned = false
        do {
            await registry!.setDeinitHandoffProbeForTesting { entries, leases in
                if entries == 1 { probe.fire() }
            }
            await registry!.setEntryStartResultHandoffForTesting {
                await handoff.arriveAndWait()
            }
            await registry!.setDeinitStartSuccessProbeForTesting { didSucceed in
                if didSucceed { success.fire() }
            }
            let snapshot = try fixture.snapshot()
            let acquire = OpenCodeServiceAcquire(
                hostGeneration: host,
                launch: .init(terminalID: TerminalSessionID(), bridgeID: UUID()),
                authorization: UUID(),
                executablePath: snapshot.runtime.executable.path,
                reportedVersion: snapshot.key.version,
                workingDirectory: snapshot.workingDirectory,
                environment: snapshot.serverEnvironment)
            _ = try await registry!.reserve(
                requestID: UUID(), acquire: acquire, snapshot: snapshot, at: .now)
            let spawned = await waitUntil(timeout: .seconds(5)) {
                (try? servicePID(fixture)) != nil
            }
            #expect(spawned)
            let pid = try #require(try servicePID(fixture))
            exit = try observeExit(pid)
            #expect(await handoff.waitUntilEntered())
            // The process started successfully; the registry has not received
            // the result yet. Abandon the registry at that exact handoff.
            registry = nil
            abandoned = true
            let deinitObserved = await waitUntil { probe.isFired }
            #expect(deinitObserved)
            await handoff.release()
            let children = [exit].compactMap { $0 }
            let gone = await joinChildren(children)
            let joined = gone && success.isFired
            guard joined else {
                fixture.retainForUnresolvedOwnership(children: children)
                Issue.record("Late-success abandonment did not eventually join its child; retained \(fixture.root.path)")
                return
            }
            #expect(try fixture.events().contains("eof"))
        } catch {
            await handoff.release()
            if !abandoned {
                // A pre-abandonment error still has an ordinary owner: join its
                // shutdown instead of substituting an emergency handoff.
                await registry?.shutdown()
            }
            registry = nil
            let children = [exit].compactMap { $0 }
            let joined = children.count == 1 ? await joinChildren(children) : false
            if !joined {
                fixture.retainForUnresolvedOwnership(children: children)
                Issue.record("Pending-start registry cleanup was inconclusive; retained the fixture and its observation")
            }
            throw error
        }
    }
}
#endif
