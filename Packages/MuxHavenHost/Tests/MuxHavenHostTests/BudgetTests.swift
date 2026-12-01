#if canImport(Darwin)
import Darwin
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenHost

@Suite("Canonical terminal memory budget", HeavyTestWork())
struct BudgetTests {
    @Test
    func worstCaseFootprintWithinBudget() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment[BudgetSubprocess.modeKey] != nil else {
            let result = try await BudgetSubprocess.run()
            print(result.output, terminator: "")
            return
        }
        guard let mode = BudgetSubprocess.childMode(environment: environment,
                                                    arguments: CommandLine.arguments, parentPID: getppid()) else {
            throw BudgetSubprocess.Failure(reason: "invalid child context", status: -1, output: "")
        }
        print("budget-child: pid=\(getpid()) parent=\(getppid()) fixture=\(BudgetSubprocess.fixture)")
        // Closed test-only modes exercise failure, IO bounds and owned timeout cleanup.
        if mode == .stall { try await Task.sleep(for: .seconds(120)) }
        if mode == .overflow { FileHandle.standardOutput.write(Data(repeating: 0x41, count: 131_072)) }
        let before = currentPhysicalFootprint()
        let screen = try CanonicalScreen(columns: 512, rows: 256)
        let patterns = [
            "\u{1B}[1;3;4;38;2;123;45;67;48;2;89;101;112m"
                + String(repeating: "A", count: 512) + "\u{1B}[0m",
            String(repeating: "界", count: 256),
            String(repeating: "e\u{0301}", count: 512)
        ].map { Array($0.utf8) }

        for line in 0..<2_256 {
            if line > 0 { screen.feed([0x0D, 0x0A]) }
            screen.feed(patterns[line % 3])
        }
        screen.feed(Array("\u{1B}]52;c;".utf8))
        screen.feed([UInt8](repeating: 0x41, count: TerminalLimits.maximumOscBytes - 64))
        screen.feed([0x07])

        withExtendedLifetime(screen) {
            let after = currentPhysicalFootprint()
            // Preserve negative deltas in the log without unsigned subtraction underflow.
            let delta = after >= before ? "\(after - before)" : "-\(before - after)"
            let growth = after >= before ? after - before : 0
            print("budget-footprint: before=\(before) after=\(after)")
            print("budget-measurement: \(delta)")
            #expect(growth <= UInt64(TerminalLimits.budgetBytesPerTerminal))
        }
        if mode == .failure {
            do {
                _ = try await BudgetSubprocess.run()
                Issue.record("Recursive budget launch was not refused")
            } catch let failure as BudgetSubprocess.Failure {
                #expect(failure.reason == "recursive launch refused")
                print("budget-recursion-guard: \(failure.reason)")
            }
            Issue.record("controlled budget child failure")
        }
    }
}
#endif
