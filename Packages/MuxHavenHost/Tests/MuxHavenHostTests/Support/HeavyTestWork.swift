import Dispatch
import Testing

/// Keep macOS's long synchronous fixtures off cooperative workers without losing test task locals.
struct HeavyTestWork: TestTrait, SuiteTrait, TestScoping {
    #if os(macOS)
    static let queue = DispatchQueue(label: "MuxHaven.tests.heavy-work", qos: .utility, attributes: .concurrent)
    #endif
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        #if os(macOS)
        try await withTaskExecutorPreference(Self.queue) {
            try await function()
        }
        #else
        // Other platforms keep their existing scheduling without relying on Apple's Dispatch overlay.
        try await function()
        #endif
    }
}
