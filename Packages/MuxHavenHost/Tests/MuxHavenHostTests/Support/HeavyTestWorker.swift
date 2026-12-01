import Dispatch
import Testing

/// Keep long CPU fixtures off the cooperative pool used by monitor deadlines.
/// Executor preference preserves Swift Testing's task-local issue attribution.
struct HeavyTestScope: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }
    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await withTaskExecutorPreference(HeavyTestExecutor.shared) { try await function() }
    }
}

private final class HeavyTestExecutor: TaskExecutor {
    static let shared = HeavyTestExecutor()
    // Bound CPU fixture contention as well as keeping it off cooperative workers.
    private let queue = DispatchQueue(label: "MuxHaven.tests.heavy", qos: .utility)

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}
