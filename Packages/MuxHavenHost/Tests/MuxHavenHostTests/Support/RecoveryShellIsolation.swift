#if canImport(Darwin)
import Darwin
import Foundation
import Testing

/// Native recovery reads the process environment. Run the real test in a child
/// rather than mutating the test runner's environment or bypassing discovery.
struct RecoveryShellIsolation: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }

    private static let childKey = "MUXHAVEN_RECOVERY_TEST_CHILD"
    private static let completed = "muxhaven-recovery-test-body-completed"
    private final class BundleMarker: NSObject {}

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        let name = test.id.moduleName + "." + test.id.nameComponents.joined(separator: "/")
        // SwiftPM selects by function; a parameterized child's cases all run.
        let filter = "^" + NSRegularExpression.escapedPattern(for: name) + "($|/)"
        let inherited = ProcessInfo.processInfo.environment
        if let childMarker = inherited[Self.childKey] {
            try #require(childMarker == "\(getppid()):\(filter)" && CommandLine.arguments.contains(filter))
            try await function()
            print(Self.completed)
            return
        }

        // Use the already-built test bundle, not SwiftPM under its build lock.
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        try #require(_NSGetExecutablePath(&path, &size) == 0)
        let runner = URL(fileURLWithPath: String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self))
            .resolvingSymlinksInPath()
        try #require(runner.lastPathComponent == "swiftpm-testing-helper")
        let executable = try #require(Bundle(for: BundleMarker.self).executableURL)

        let home = FileManager.default.temporaryDirectory.appendingPathComponent("MH-recovery-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let log = home.appendingPathComponent("child.log")
        try Data().write(to: log)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }

        let child = Process()
        child.executableURL = runner
        child.arguments = ["--test-bundle-path", executable.path, "--filter", filter,
                           "--testing-library", "swift-testing", "--no-parallel"]
        var environment = inherited.filter { ["DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH"].contains($0.key) }
        // Leave ZDOTDIR unset so each recovery target's HOME selects its profiles.
        environment["HOME"] = home.path
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        environment[Self.childKey] = "\(getpid()):\(filter)"
        child.environment = environment
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = output
        child.standardError = output
        try child.run()
        defer { Self.stopIfRunning(child) }
        let deadline = ContinuousClock.now + .seconds(60)
        while child.isRunning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!child.isRunning, "Recovery test subprocess exceeded its deadline: \(name)")
        let text = try String(contentsOf: log, encoding: .utf8)
        try #require(child.terminationReason == .exit && child.terminationStatus == 0,
                     "Recovery test subprocess failed: \(text)")
        try #require(text.split(separator: "\n").contains(Substring(Self.completed)),
                     "Recovery test subprocess did not run \(name): \(text)")
    }

    private static func stopIfRunning(_ child: Process) {
        guard child.isRunning else { return }
        _ = kill(child.processIdentifier, SIGKILL)
        let deadline = ContinuousClock.now + .seconds(1)
        while child.isRunning && ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.005) }
        #expect(!child.isRunning, "Recovery test subprocess cleanup unconfirmed")
    }
}
#endif
