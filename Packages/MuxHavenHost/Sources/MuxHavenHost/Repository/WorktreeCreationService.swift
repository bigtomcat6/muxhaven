import Foundation
import MuxHavenCore

/// Host-owned mutation lifetimes. Cancellation can stop preflight; after checkout starts,
/// only Host shutdown interrupts it. Git may already have left a branch or directory.
actor WorktreeCreationService {
    private struct Operation {
        let request: WorktreeCreation
        let task: Task<GitWorktree, any Error>
        let control: WorktreeMutationControl
        var completedAt: Date?
    }
    private var operations: [UUID: Operation] = [:]
    private let capacity: Int
    private let now: @Sendable () -> Date
    private var accepting = true
    init(capacity: Int = 128, now: @escaping @Sendable () -> Date = { Date() }) {
        self.capacity = min(128, max(1, capacity)); self.now = now
    }
    func create(_ request: WorktreeCreation, operationID: UUID,
                performControlled: @escaping @Sendable (WorktreeMutationControl) async throws -> GitWorktree) async throws -> GitWorktree {
        guard accepting, !Task.isCancelled else { throw RepositoryProblem.cancelled }
        try Self.validate(request)
        let current = now()
        operations = operations.filter { $0.value.completedAt.map { current.timeIntervalSince($0) < 120 } ?? true }
        if let previous = operations[operationID] {
            guard previous.request == request else { throw RepositoryProblem.invalidRequest }
            return try await value(previous.task, operationID: operationID)
        }
        guard operations.count < capacity else { throw RepositoryProblem.busy }
        let control = WorktreeMutationControl()
        let task = Task { [self] in
            let result: Result<GitWorktree, any Error>
            do { result = .success(try await performControlled(control)) } catch { result = .failure(error) }
            completed(operationID)
            return try result.get()
        }
        operations[operationID] = Operation(request: request, task: task, control: control)
        return try await value(task, operationID: operationID)
    }
    private func value(_ task: Task<GitWorktree, any Error>, operationID: UUID) async throws -> GitWorktree {
        try await withTaskCancellationHandler { try await task.value } onCancel: {
            Task { await self.cancelBeforeMutation(operationID) }
        }
    }
    func cancelBeforeMutation(_ id: UUID) {
        if let operation = operations[id], operation.control.cancelBeforeMutation() { operation.task.cancel() }
    }
    private func completed(_ id: UUID) { operations[id]?.completedAt = now() }
    /// Atomically refuse idle stop or fence new mutation admission before shutdown.
    func prepareForIdleStop() throws {
        guard operations.values.allSatisfy({ $0.completedAt != nil }) else { throw RepositoryProblem.busy }
        accepting = false
    }
    func shutdown() async {
        accepting = false
        let tasks = operations.values.filter { $0.completedAt == nil }.map(\.task)
        for task in tasks { task.cancel() }
        for task in tasks { _ = await task.result }
        operations.removeAll()
    }
    private static func validate(_ request: WorktreeCreation) throws {
        let values = [request.sourceDirectory, request.destination, request.newBranch, request.baseCommit]
        guard values.allSatisfy({ !$0.isEmpty && !$0.utf8.contains(0) }),
              values.reduce(0, { $0 + $1.utf8.count }) <= 262_144,
              request.sourceDirectory.hasPrefix("/"), request.destination.hasPrefix("/"),
              !request.newBranch.hasPrefix("-"), !request.newBranch.hasPrefix("@{"),
              request.newBranch.utf8.count <= 1_024, request.baseCommit.utf8.count <= 1_024 else { throw RepositoryProblem.invalidRequest }
    }
}


/// The preflight/checkout transition and cancellation are atomic across actor/task callbacks.
/// A started checkout can only be interrupted by Host shutdown, never by losing its GUI.
final class WorktreeMutationControl: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var cancelled = false
    func beginMutation() throws {
        try lock.withLock {
            guard !cancelled, !Task.isCancelled else { throw RepositoryProblem.cancelled }
            started = true
        }
    }
    func cancelBeforeMutation() -> Bool {
        lock.withLock { guard !started else { return false }; cancelled = true; return true }
    }
}
