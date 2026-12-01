#if os(macOS)
import AppKit
import Foundation
import Synchronization
import Testing
import MuxHavenCore
@testable import MuxHavenHost
@testable import MuxHavenMac

@MainActor struct BranchRefreshTests {
    init() { _ = NSApplication.shared }

    @Test func sharedRepositoryFansOutAndHiddenModelReleasesLifecycleTasks() async throws {
        let f = try RepositoryFixture(); defer { f.close() }
        let reads = Mutex(0)
        let branchClock = RefreshClock(), healthClock = RefreshClock()
        var model: AppModel? = AppModel(host: BranchHealthHost(), isDemo: true,
                                       branchReadService: BranchReadService(readHead: { _ in reads.withLock { $0 += 1 }; return .branch("fresh") }),
                                       branchSleep: { try await branchClock.sleep() }, healthSleep: { try await healthClock.sleep() })
        let modelStillAlive = { [weak model] in model != nil }
        let other = TerminalSession(title: "other", workingDirectory: f.root.path, harness: .shell, process: .running)
        model?.apply([f.session, other])
        await model?.start()
        await branchClock.waitForSleeps(1)
        #expect(reads.withLock { $0 } == 1)
        #expect(model?.store.entries[f.session.id]?.head == .branch("fresh"))
        #expect(model?.store.entries[other.id]?.head == .branch("fresh"))
        let branchTask = model?.branchRefreshTask
        model?.windowIsVisible = false
        await branchTask?.value
        model = nil
        #expect(!modelStillAlive())
        await branchClock.close(); await healthClock.close()
    }

    @Test func failedRequestedHeadClearsPreviousValue() async throws {
        let f = try RepositoryFixture(); defer { f.close() }
        let store = SessionPresentationStore()
        store.register(f.session)
        let other = TerminalSession(title: "other", workingDirectory: f.root.path, harness: .shell, process: .running)
        let service = BranchReadService()
        let initialKeys = store.beginHeadRefresh(generation: 1)
        store.applyHeads(await service.read(gitDirectories: initialKeys), generation: 1)
        #expect(store.entries[f.session.id]?.head == .branch("main"))
        let keys = store.beginHeadRefresh(generation: 2)
        store.register(other)
        try FileManager.default.removeItem(at: f.git.appendingPathComponent("HEAD"))
        store.applyHeads(await service.read(gitDirectories: keys), generation: 2)
        #expect(store.entries[f.session.id]?.head == nil)
        #expect(store.entries[other.id]?.head == .branch("main"))
        #expect(!store.hasHeadRefreshSnapshot)
    }

    @Test func lateResultCannotUpdateReplacedEntry() throws {
        let f = try RepositoryFixture(); defer { f.close() }
        let other = try RepositoryFixture(); defer { other.close() }
        let store = SessionPresentationStore()
        store.register(f.session)
        let key = try #require(store.beginHeadRefresh(generation: 1).first)
        store.remove(f.session.id)
        var replacement = f.session
        replacement.workingDirectory = other.root.path
        store.register(replacement)
        store.remove(f.session.id)
        store.register(f.session)
        store.applyHeads([key: .branch("stale")], generation: 1)
        #expect(store.entries[f.session.id]?.head == .branch("main"))
        _ = store.beginHeadRefresh(generation: 2)
        store.invalidateHeadRefresh()
        store.applyHeads([:], generation: 2)
        #expect(store.entries[f.session.id]?.head == .branch("main"))
        _ = store.beginHeadRefresh(generation: 3)
        _ = store.beginHeadRefresh(generation: 4)
        store.applyHeads([:], generation: 3)
        #expect(store.hasHeadRefreshSnapshot)
        store.applyHeads([key: .branch("fresh")], generation: 4)
        #expect(store.entries[f.session.id]?.head == .branch("fresh"))
    }

    @Test func hiddenWindowDoesNotRead() async throws {
        let f = try RepositoryFixture(); defer { f.close() }
        let reads = Mutex(0)
        let clock = RefreshClock()
        let model = AppModel(host: BranchHealthHost(), isDemo: true,
                             branchReadService: BranchReadService(readHead: { _ in reads.withLock { $0 += 1 }; return .branch("new") }),
                             branchSleep: { try await clock.sleep() }, healthSleep: { try await clock.sleep() })
        model.apply([f.session]); model.windowIsVisible = false
        await model.start()
        for tick in 1...3 {
            await clock.waitForSleeps(tick)
            await clock.advance()
        }
        #expect(reads.withLock { $0 } == 0)
        try await model.prepareToQuit(ending: nil)
        await clock.close()
    }

    @Test func foregroundRefreshesOnce() async throws {
        let f = try RepositoryFixture(); defer { f.close() }
        let reads = Mutex(0)
        let branchClock = RefreshClock(), healthClock = RefreshClock()
        let model = AppModel(host: BranchHealthHost(), isDemo: true,
                             branchReadService: BranchReadService(readHead: { _ in reads.withLock { $0 += 1 }; return .branch("fresh") }),
                             branchSleep: { try await branchClock.sleep() }, healthSleep: { try await healthClock.sleep() })
        model.apply([f.session]); model.windowIsVisible = false
        await model.start()
        model.windowIsVisible = true
        await branchClock.waitForSleeps(1)
        #expect(reads.withLock { $0 } == 1)
        #expect(model.store.entries[f.session.id]?.head == .branch("fresh"))
        model.windowIsVisible = true
        #expect(reads.withLock { $0 } == 1)
        await branchClock.advance()
        await branchClock.waitForSleeps(2)
        #expect(reads.withLock { $0 } == 2)
        try await model.prepareToQuit(ending: nil)
        await branchClock.close(); await healthClock.close()
    }

    @Test func healthChecksContinueWhenHidden() async throws {
        let host = BranchHealthHost(), clock = RefreshClock()
        let model = AppModel(host: host, isDemo: true, healthSleep: { try await clock.sleep() })
        model.windowIsVisible = false
        await model.start()
        await clock.waitForSleeps(1)
        let before = await host.healthReads
        await clock.advance()
        await clock.waitForSleeps(2)
        #expect(await host.healthReads == before + 1)
        try await model.prepareToQuit(ending: nil)
        await clock.close()
    }

    @Test func hideShowDuringCancelledReadKeepsOneInFlightAndDiscardsOldGeneration() async throws {
        let f = try RepositoryFixture(); defer { f.close() }
        let entered = RefreshClock(), branchClock = RefreshClock(), healthClock = RefreshClock()
        let release = DispatchSemaphore(value: 0)
        let releaseSecond = DispatchSemaphore(value: 0)
        defer { release.signal(); releaseSecond.signal() }
        let reads = Mutex(0)
        let service = BranchReadService(readHead: { _ in
            #expect(!Thread.isMainThread)
            let count = reads.withLock { $0 += 1; return $0 }
            if count == 1 {
                Task { await entered.advance() }
                #expect(release.wait(timeout: .now() + 10) == .success)
            } else if count == 2 {
                Task { await entered.advance() }
                #expect(releaseSecond.wait(timeout: .now() + 10) == .success)
            }
            return .branch(count == 1 ? "obsolete" : "current")
        })
        let model = AppModel(host: BranchHealthHost(), isDemo: true, branchReadService: service,
                             branchSleep: { try await branchClock.sleep() }, healthSleep: { try await healthClock.sleep() })
        model.apply([f.session])
        // Register an asynchronous event before starting the blocking queue read.
        let began = Task { try await entered.sleep() }
        await entered.waitForSleeps(1)
        await model.start()
        _ = try await began.value
        let old = model.branchRefreshTask
        model.windowIsVisible = false
        #expect(!model.store.hasHeadRefreshSnapshot)
        model.windowIsVisible = true
        model.windowIsVisible = false
        model.windowIsVisible = true
        #expect(model.branchRefreshTask != nil)
        #expect(model.branchGeneration == 1)
        #expect(reads.withLock { $0 } == 1)
        #expect(model.store.entries[f.session.id]?.head == .branch("main"))
        let secondBegan = Task { try await entered.sleep() }
        await entered.waitForSleeps(2)
        release.signal()
        await old?.value
        _ = try await secondBegan.value
        #expect(model.branchGeneration == 2)
        #expect(model.store.entries[f.session.id]?.head == .branch("main"))
        releaseSecond.signal()
        await branchClock.waitForSleeps(1)
        #expect(reads.withLock { $0 } == 2)
        #expect(model.store.entries[f.session.id]?.head == .branch("current"))
        try await model.prepareToQuit(ending: nil)
        #expect(model.branchRefreshTask == nil)
        #expect(!model.store.hasHeadRefreshSnapshot)
        await entered.close(); await branchClock.close(); await healthClock.close()
    }
}

private struct RepositoryFixture {
    let root: URL
    let git: URL
    let session: TerminalSession
    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        git = root.appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: git.appendingPathComponent("HEAD"))
        session = TerminalSession(title: "test", workingDirectory: root.path, harness: .shell, process: .running)
    }
    func close() { try? FileManager.default.removeItem(at: root) }
}

/// Async clock boundary; no cooperative thread blocks. Cancellation also releases its waiter.
private actor RefreshClock {
    private var count = 0
    private var sleepers: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var cancelled: Set<UUID> = []
    private var observers: [UUID: (target: Int, continuation: CheckedContinuation<Void, Never>)] = [:]
    private var deadlines: [UUID: Task<Void, Never>] = [:]
    private var closed = false
    func sleep() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                count += 1
                if closed || cancelled.remove(id) != nil || Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else { sleepers[id] = continuation; setDeadline(id) }
                let ready = observers.filter { $0.value.target <= count }
                for (id, observer) in ready {
                    observers.removeValue(forKey: id)
                    deadlines.removeValue(forKey: id)?.cancel()
                    observer.continuation.resume()
                }
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func cancel(_ id: UUID) {
        deadlines.removeValue(forKey: id)?.cancel()
        if let continuation = sleepers.removeValue(forKey: id) { continuation.resume(throwing: CancellationError()) }
        else { cancelled.insert(id) }
    }
    func waitForSleeps(_ target: Int) async {
        if count >= target { return }
        let id = UUID()
        await withCheckedContinuation {
            observers[id] = (target, $0)
            setDeadline(id)
        }
    }
    private func setDeadline(_ id: UUID) {
        deadlines[id] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            await self?.expire(id)
        }
    }
    private func expire(_ id: UUID) {
        deadlines.removeValue(forKey: id)
        Issue.record("Branch refresh fixture gate exceeded its deadline")
        sleepers.removeValue(forKey: id)?.resume(throwing: CancellationError())
        observers.removeValue(forKey: id)?.continuation.resume()
    }
    func advance() {
        let pending = sleepers; sleepers.removeAll()
        for (id, continuation) in pending {
            deadlines.removeValue(forKey: id)?.cancel()
            continuation.resume()
        }
    }
    func close() {
        closed = true
        for deadline in deadlines.values { deadline.cancel() }
        deadlines.removeAll()
        let pending = sleepers; sleepers.removeAll()
        for continuation in pending.values { continuation.resume(throwing: CancellationError()) }
        for observer in observers.values { observer.continuation.resume() }
        observers.removeAll()
    }
}

private actor BranchHealthHost: TerminalHost {
    var healthReads = 0
    func availabilityProblem() -> String? { healthReads += 1; return nil }
    func create(_ spec: TerminalLaunchSpec) throws -> TerminalSession { throw TerminalHostError.notRunning }
    func sessions() -> [TerminalSession] { [] }
    func attach(_ id: TerminalSessionID) throws -> TerminalAttachment { throw TerminalHostError.notRunning }
    func detach(_ id: UUID) {}
    func setFocus(_ id: UUID, focused: Bool) {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) {}
    func terminate(_ id: TerminalSessionID) {}
    func forget(_ id: TerminalSessionID) {}
    func preview(_ id: TerminalSessionID, lines: Int) -> [String] { [] }
    func setAppearance(_ appearance: TerminalAppearance) {}
    func sessionUpdates() -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
}
#endif
