#if canImport(Darwin)
import Darwin
import Foundation
import Testing

@Suite(HeavyTestWork())
struct BudgetIsolationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LIBDISPATCH_COOPERATIVE_POOL_STRICT"] == "1"))
    func childWaitDoesNotBlockCooperativeProgress() async throws {
        let start = ContinuousClock.now
        let child = Task {
            do {
                _ = try await BudgetSubprocess.run(mode: .stall, timeout: 1)
                return "unexpected success"
            } catch let failure as BudgetSubprocess.Failure { return failure.reason }
        }
        try await Task.sleep(for: .milliseconds(20))
        #expect(ContinuousClock.now - start < .milliseconds(500))
        #expect(try await child.value == "deadline")
    }

    // Removing process isolation, broadening selection, or swallowing child failure must fail here.
    @Test func separatePIDAndFailurePropagateWhileHeavyTestIsActive() async throws {
        let pressure = UnsafeMutableRawPointer.allocate(byteCount: 96 * 1_024 * 1_024, alignment: 4096)
        defer { pressure.deallocate() }
        memset(pressure, 0x5A, 96 * 1_024 * 1_024)
        defer { #expect(pressure.load(as: UInt8.self) == 0x5A) }

        let result = try await BudgetSubprocess.run()
        #expect(result.pid != getpid())
        #expect(result.parentPID == getpid())
        #expect(result.fixture == "MuxHavenHostTests.BudgetTests/worstCaseFootprintWithinBudget()")
        #expect(result.growth > 0)
        #expect(result.growth <= 67_108_864)
        #expect(result.output.contains("budget-measurement: \(result.delta)"))

        do {
            _ = try await BudgetSubprocess.run(mode: .failure)
            Issue.record("The parent swallowed the failing fixture's exit status")
        } catch let failure as BudgetSubprocess.Failure {
            #expect(failure.output.contains("controlled budget child failure"))
            #expect(failure.output.contains("budget-measurement:"))
            #expect(failure.output.contains("budget-recursion-guard: recursive launch refused"))
            #expect(failure.status != 0)
            print("budget-isolation-regression: parent=\(getpid()) child=\(result.pid) fixture=\(result.fixture) delta=\(result.delta) pressure-bytes=100663296 failure-status=\(failure.status)")
        }
    }

    @Test func childModeRequiresOwnedParentAndExactSelection() {
        let arguments = ["runner", "--filter", "^MuxHavenHostTests\\.BudgetTests/worstCaseFootprintWithinBudget\\(\\)/"]
        #expect(BudgetSubprocess.childMode(environment: [:], arguments: arguments, parentPID: 42) == nil)
        #expect(BudgetSubprocess.childMode(environment: ["MUXHAVEN_BUDGET_CHILD": "42:fixture"], arguments: arguments, parentPID: 42) == .fixture)
        #expect(BudgetSubprocess.childMode(environment: ["MUXHAVEN_BUDGET_CHILD": "41:failure"], arguments: arguments, parentPID: 42) == nil)
        #expect(BudgetSubprocess.childMode(environment: ["MUXHAVEN_BUDGET_CHILD": "42:arbitrary"], arguments: arguments, parentPID: 42) == nil)
        #expect(BudgetSubprocess.childMode(environment: ["MUXHAVEN_BUDGET_CHILD": "42:failure"], arguments: ["runner", "--filter", "BudgetTests"], parentPID: 42) == nil)
        #expect(BudgetSubprocess.childMode(environment: ["MUXHAVEN_BUDGET_CHILD": "42:failure"], arguments: arguments + ["--filter", ".*"], parentPID: 42) == nil)
    }

    @Test func childDeadlineAndOutputAreBounded() async throws {
        for mode in [BudgetSubprocess.Mode.stall, .overflow] {
            let start = ContinuousClock.now
            do {
                // The overflow child has to start and fill its output first; only its limit may end it.
                _ = try await BudgetSubprocess.run(mode: mode, timeout: mode == .stall ? 0.5 : 60)
                Issue.record("Unbounded child was accepted")
            } catch let failure as BudgetSubprocess.Failure {
                #expect(failure.output.utf8.count <= 65_536)
                #expect(failure.reason == (mode == .stall ? "deadline" : "output limit"))
            }
            if mode == .stall { #expect(ContinuousClock.now - start < .seconds(5)) }
        }
    }
}
#endif
