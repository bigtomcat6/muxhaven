import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(.serialized)
struct WorktreeOperationTests {
    @Test func identicalIDsJoinAndChangedPayloadCannotJoinOrReplay() async throws {
        let service = WorktreeCreationService(), calls = WorktreeOperationProbe()
        let a = WorktreeCreation(sourceDirectory: "/repo", destination: "/new", newBranch: "new", baseCommit: "HEAD"), id = UUID()
        let perform: @Sendable (WorktreeMutationControl) async throws -> GitWorktree = { _ in await calls.run(); return GitWorktree(path: "/new", branch: "new") }
        async let first = service.create(a, operationID: id, performControlled: perform)
        async let second = service.create(a, operationID: id, performControlled: perform)
        #expect(try await first == second)
        for request in [WorktreeCreation(sourceDirectory: "/other", destination: "/new", newBranch: "new", baseCommit: "HEAD"),
                        WorktreeCreation(sourceDirectory: "/repo", destination: "/different", newBranch: "new", baseCommit: "HEAD"),
                        WorktreeCreation(sourceDirectory: "/repo", destination: "/new", newBranch: "other", baseCommit: "HEAD"),
                        WorktreeCreation(sourceDirectory: "/repo", destination: "/new", newBranch: "new", baseCommit: "other")] {
            await #expect(throws: RepositoryProblem.invalidRequest) { _ = try await service.create(request, operationID: id, performControlled: perform) }
        }
        #expect(await calls.count == 1)
    }
    @Test func activeMutationsAreNotExpiredOrEvictedAtCapacity() async throws {
        let clock = WorktreeOperationClock(), service = WorktreeCreationService(capacity: 2, now: { clock.date }), gate = WorktreeOperationGate()
        let request = WorktreeCreation(sourceDirectory: "/repo", destination: "/new", newBranch: "new", baseCommit: "HEAD")
        let firstID = UUID(), secondID = UUID()
        let first = Task { try await service.create(request, operationID: firstID) { _ in await gate.hold(); return GitWorktree(path: "/new") } }
        let second = Task { try await service.create(request, operationID: secondID) { _ in await gate.hold(); return GitWorktree(path: "/new") } }
        for _ in 0..<500 where await gate.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await gate.count == 2); clock.advance(121)
        await #expect(throws: RepositoryProblem.busy) { _ = try await service.create(request, operationID: UUID()) { _ in GitWorktree(path: "/unexpected") } }
        await gate.release(); _ = try await first.value; _ = try await second.value
        clock.advance(121)
        #expect(try await service.create(request, operationID: UUID()) { _ in GitWorktree(path: "/after-expiry") }.path == "/after-expiry")
    }
}
private actor WorktreeOperationProbe { var count = 0; func run() async { count += 1; try? await Task.sleep(for: .milliseconds(20)) } }
private actor WorktreeOperationGate {
    var count = 0; private var waiters: [CheckedContinuation<Void,Never>] = []
    func hold() async { count += 1; await withCheckedContinuation { waiters.append($0) } }
    func release() { let all = waiters; waiters.removeAll(); for w in all { w.resume() } }
}
/// The test clock is shared by a cache actor and test task; all access is locked.
private final class WorktreeOperationClock: @unchecked Sendable {
    private let lock = NSLock(); private var value = Date(timeIntervalSince1970: 1_000)
    var date: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value.addTimeInterval(seconds) } }
}
