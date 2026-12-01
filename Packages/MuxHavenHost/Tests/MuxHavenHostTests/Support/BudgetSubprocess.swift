#if canImport(Darwin)
import Darwin
import Foundation

enum BudgetSubprocess {
    static let filter = "^MuxHavenHostTests\\.BudgetTests/worstCaseFootprintWithinBudget\\(\\)/"
    static let fixture = "MuxHavenHostTests.BudgetTests/worstCaseFootprintWithinBudget()"
    static let modeKey = "MUXHAVEN_BUDGET_CHILD"
    private final class BundleMarker: NSObject {}
    enum Mode: String { case fixture, failure, stall, overflow }
    struct Result {
        let pid: Int32
        let parentPID: Int32
        let fixture: String
        let delta: String
        let growth: UInt64
        let output: String
    }
    struct Failure: Error, CustomStringConvertible {
        let reason: String
        let status: Int32
        let output: String
        var description: String { "Budget child \(reason) (status \(status)):\n\(output)" }
    }
    static func childMode(environment: [String: String], arguments: [String], parentPID: Int32) -> Mode? {
        guard let value = environment[modeKey],
              value.hasPrefix("\(parentPID):"),
              let mode = Mode(rawValue: String(value.dropFirst("\(parentPID):".count))),
              arguments.filter({ $0 == "--filter" }).count == 1,
              let index = arguments.firstIndex(of: "--filter"),
              arguments.indices.contains(index + 1), arguments[index + 1] == filter
        else { return nil }
        return mode
    }
    static func run(mode: Mode = .fixture, timeout: TimeInterval = 60) async throws -> Result {
        let inherited = ProcessInfo.processInfo.environment
        guard inherited[modeKey] == nil else {
            throw Failure(reason: "recursive launch refused", status: -1, output: "")
        }
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&path, &size) == 0 else {
            throw Failure(reason: "runner path unavailable", status: -1, output: "")
        }
        let runnerPath = String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let runner = URL(fileURLWithPath: runnerPath).resolvingSymlinksInPath()
        let bundle = Bundle(for: BundleMarker.self)
        guard runner.lastPathComponent == "swiftpm-testing-helper",
              bundle.bundleURL.pathExtension == "xctest",
              let executable = bundle.executableURL else {
            throw Failure(reason: "unsupported runner", status: -1, output: "")
        }
        let child = Process(), pipe = Pipe()
        child.executableURL = runner
        // Verified against the current SwiftPM helper; do not invoke SwiftPM under its build lock.
        child.arguments = ["--test-bundle-path", executable.path, "--filter", filter,
                           "--testing-library", "swift-testing"]
        child.environment = inherited.filter { ["DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH"].contains($0.key) }
        child.environment?[modeKey] = "\(getpid()):\(mode.rawValue)"
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = pipe
        child.standardError = pipe
        defer {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            throw Failure(reason: "nonblocking pipe unavailable", status: -1, output: "")
        }
        try child.run()
        try? pipe.fileHandleForWriting.close()
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var bytes = Data()
        var reason: String?
        var observedExit = false
        var buffer = [UInt8](repeating: 0, count: 4096)
        repeat {
            while true {
                let count = read(fd, &buffer, buffer.count)
                if count <= 0 {
                    if count < 0 && errno != EAGAIN && errno != EINTR { reason = "pipe read" }
                    break
                }
                let remaining = 65_536 - bytes.count
                bytes.append(contentsOf: buffer.prefix(min(count, remaining)))
                if count > remaining { reason = "output limit"; break }
                if ProcessInfo.processInfo.systemUptime >= deadline { reason = "deadline"; break }
            }
            if ProcessInfo.processInfo.systemUptime >= deadline { reason = reason ?? "deadline" }
            if reason != nil { break }
            if !child.isRunning {
                if observedExit { break }
                observedExit = true
                continue // Drain the final bytes even if exit raced the last EAGAIN.
            }
            do { try await Task.sleep(for: .milliseconds(5)) }
            catch { reason = "cancelled"; break }
        } while true
        if reason != nil && child.isRunning {
            child.terminate()
            let grace = ProcessInfo.processInfo.systemUptime + 0.25
            while child.isRunning && ProcessInfo.processInfo.systemUptime < grace {
                // Cleanup must finish even if the awaiting test was cancelled.
                await pauseForCleanup()
            }
            // Only this still-owned Process handle may be signalled; never search/stash PIDs.
            if child.isRunning { _ = kill(child.processIdentifier, SIGKILL) }
            let reapDeadline = ProcessInfo.processInfo.systemUptime + 1
            while child.isRunning && ProcessInfo.processInfo.systemUptime < reapDeadline {
                await pauseForCleanup()
            }
        }
        let output = String(decoding: bytes, as: UTF8.self)
        guard !child.isRunning else {
            throw Failure(reason: "owned child cleanup unconfirmed", status: -1, output: output)
        }
        // The bounded loop observed termination and drained output. Do not add a
        // second, unbounded run-loop wait before reading the published exit status.
        guard reason == nil, child.terminationReason == .exit, child.terminationStatus == 0 else {
            throw Failure(reason: reason ?? "fixture failed", status: child.terminationStatus, output: output)
        }
        let lines = output.split(separator: "\n").map(String.init)
        let marker = "budget-child: pid=\(child.processIdentifier) parent=\(getpid()) fixture=\(fixture)"
        let measurements = lines.filter { $0.hasPrefix("budget-measurement: ") }
        guard lines.filter({ $0 == marker }).count == 1,
              lines.filter({ $0.hasPrefix("◇ Test ") && !$0.hasPrefix("◇ Test run ") }).count == 1,
              lines.contains("◇ Test worstCaseFootprintWithinBudget() started."),
              output.contains("Test run with 1 test in 1 suite passed"),
              measurements.count == 1,
              let delta = measurements.first?.dropFirst("budget-measurement: ".count),
              let signed = Int64(delta) else {
            throw Failure(reason: "fixture selection/measurement missing", status: 0, output: output)
        }
        return Result(pid: child.processIdentifier, parentPID: getpid(), fixture: fixture,
                      delta: String(delta), growth: UInt64(max(0, signed)), output: output)
    }

    private static func pauseForCleanup() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(5)) { continuation.resume() }
        }
    }
}
#endif
