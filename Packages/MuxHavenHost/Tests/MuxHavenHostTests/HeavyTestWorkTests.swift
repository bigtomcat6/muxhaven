import Dispatch
import Testing

#if os(macOS)
@Suite(HeavyTestWork())
struct HeavyTestWorkTests {
    @Test func synchronousBodyRetainsItsTestContextOnTheWorkQueue() throws {
        try expectWorkQueue(testName: #function)
    }

    @Test(arguments: [false, true])
    func parameterizedBodyRetainsItsExecutorAfterSuspension(suspend: Bool) async throws {
        try expectWorkQueue(testName: #function)
        if suspend { await Task.yield() }
        try expectWorkQueue(testName: #function)
    }

    private func expectWorkQueue(testName: String) throws {
        #expect(Test.current?.name == testName)
        try #require(withUnsafeCurrentTask { $0?.unownedTaskExecutor != nil },
                     "Heavy test bodies must not use the default cooperative executor")
        dispatchPrecondition(condition: .onQueue(HeavyTestWork.queue))
    }
}
#endif
