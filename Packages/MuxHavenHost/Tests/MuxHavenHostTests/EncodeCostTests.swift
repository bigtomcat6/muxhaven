import Dispatch
import MuxHavenCore
import Testing
@testable import MuxHavenHost

@Suite("Presentation encode cost (measurement only)", .serialized, HeavyTestScope())
struct EncodeCostTests {
    private func worstCase() async throws -> CanonicalScreen {
        // Keep identical to Task 11's BudgetTests fixture, including the near-cap OSC.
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
            if line % 64 == 0 { await Task.yield() }
        }
        screen.feed(Array("\u{1B}]52;c;".utf8))
        screen.feed([UInt8](repeating: 0x41, count: TerminalLimits.maximumOscBytes - 64))
        screen.feed([0x07])
        return screen
    }

    private func shellLine(_ index: Int) -> [UInt8] {
        let lines = [
            "\u{1B}[32mdev@fixture\u{1B}[0m $ git status --short",
            " \u{1B}[31mM\u{1B}[0m Sources/Example.swift",
            "\u{1B}[36m[build]\u{1B}[0m Compiling Example module",
            "\u{1B}[32mPASS\u{1B}[0m example test"
        ]
        return Array("\(lines[index % lines.count]) [\(index)]".utf8)
    }

    private func typicalShell() async throws -> CanonicalScreen {
        let screen = try CanonicalScreen(columns: 160, rows: 48)
        for line in 0..<2_048 {
            if line > 0 { screen.feed([0x0D, 0x0A]) }
            screen.feed(shellLine(line))
            if line % 64 == 0 { await Task.yield() }
        }
        return screen
    }

    @Test func medianOfFiveEncodingCalls() async throws {
        #if DEBUG
        let configuration = "debug-not-for-review"
        #else
        let configuration = "release"
        #endif
        for workload in ["a-worst-full", "b-shell-full", "c-shell-update", "d-prompt-character"] {
            var times: [UInt64] = []
            var outputs: [[UInt8]] = []
            var baselines: [[UInt8]] = []
            for _ in 0..<5 {
                // All parsing, sanity checks and initial cache priming are outside the timer.
                let screen = try await workload == "a-worst-full" ? worstCase() : typicalShell()
                let before = screen.terminal.contentSnapshot(region: .history(maximumScrollbackRows: 2_000))
                let columns = workload == "a-worst-full" ? 512 : 160
                let rows = workload == "a-worst-full" ? 256 : 48
                try #require(before.rows.count == 2_000 + rows)
                try #require(before.rows.allSatisfy { $0.cells.count == columns })
                if workload == "a-worst-full" {
                    try #require(before.rows[0].text == String(repeating: "A", count: 512))
                    try #require(before.rows[0].cells[0].attribute.fg == .trueColor(red: 123, green: 45, blue: 67))
                    try #require(before.rows[1].cells[0].text == "界" && before.rows[1].cells[0].width == 2)
                    try #require(before.rows[2].cells[0].text == "e\u{0301}")
                } else {
                    try #require(before.rows[0].text.hasSuffix("[0]"))
                    try #require(before.rows.last?.text.hasSuffix("[2047]") == true)
                    try #require(before.rows[0].cells[0].attribute.fg == .ansi256(code: 2))
                }
                var encoder = PresentationEncoder()
                if workload == "d-prompt-character" {
                    // Replace the final live row with a prompt without advancing history.
                    screen.feed(Array("\r\u{1B}[2K\u{1B}[32mdev@fixture\u{1B}[0m $ ".utf8))
                    baselines.append(encoder.fullResync(from: screen))
                    screen.feed(Array("x".utf8))
                    let after = screen.terminal.contentSnapshot(region: .history(maximumScrollbackRows: 2_000))
                    try #require(after.liveTopRow == before.liveTopRow)
                    try #require(after.rows.count == 2_048)
                    try #require(after.rows.last?.text == "dev@fixture $ x")
                }
                if workload == "c-shell-update" {
                    baselines.append(encoder.fullResync(from: screen))
                    for line in 2_048..<2_148 {
                        screen.feed([0x0D, 0x0A])
                        screen.feed(shellLine(line))
                    }
                    let after = screen.terminal.contentSnapshot(region: .history(maximumScrollbackRows: 2_000))
                    try #require(after.liveTopRow == before.liveTopRow + 100)
                    try #require(after.rows.count == 2_048)
                    try #require(after.rows.last?.text.hasSuffix("[2147]") == true)
                }
                let bytes: [UInt8]
                let elapsed: UInt64
                if workload == "c-shell-update" || workload == "d-prompt-character" {
                    let start = DispatchTime.now().uptimeNanoseconds
                    bytes = encoder.update(from: screen)
                    elapsed = DispatchTime.now().uptimeNanoseconds - start
                } else {
                    let start = DispatchTime.now().uptimeNanoseconds
                    bytes = encoder.fullResync(from: screen)
                    elapsed = DispatchTime.now().uptimeNanoseconds - start
                }
                times.append(elapsed)
                outputs.append(bytes)

                try #require(!bytes.isEmpty)
                let text = String(decoding: bytes, as: UTF8.self)
                try #require(text.contains("\u{1B}[3J") == (workload == "a-worst-full" || workload == "b-shell-full"))
                let replica = ReplicaTerminal(columns: columns, rows: rows)
                if let baseline = baselines.last { replica.feed(baseline) }
                replica.feed(bytes)
                expectConverged(screen, replica, historyLines: 2_000)
                // Fixture work and convergence checks are outside the timer;
                // let deadline-sensitive monitor tests progress between samples.
                await Task.yield()
            }
            // Retain every measured output and priming frame until all five calls finish.
            withExtendedLifetime((outputs, baselines)) {
                let counts = outputs.map(\.count)
                #expect(Set(counts).count == 1)
                print("encode-cost: configuration=\(configuration) workload=\(workload) ns=\(times) bytes=\(counts) median-ns=\(times.sorted()[2])")
            }
        }
    }
}
