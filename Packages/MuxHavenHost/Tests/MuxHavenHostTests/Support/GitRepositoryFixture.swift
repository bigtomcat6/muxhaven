#if canImport(Darwin)
import Foundation
import Darwin

/// Every command/config/fixture is private to this disposable test root.
final class GitRepositoryFixture: Sendable {
    let root: URL
    let a: URL
    let b: URL
    let environment: [String: String]
    init() throws {
        guard let physical = realpath(FileManager.default.temporaryDirectory.path, nil) else { throw FixtureFailure.command(-errno) }
        defer { free(physical) }
        root = URL(fileURLWithPath: String(cString: physical), isDirectory: true).appendingPathComponent("MH-git-" + UUID().uuidString)
        a = root.appendingPathComponent("repository A 雪")
        b = root.appendingPathComponent("repository B")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let home = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        environment = ["HOME": home.path, "XDG_CONFIG_HOME": home.appendingPathComponent(".config").path,
                       "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
                       "PATH": "/usr/bin:/bin", "LC_ALL": "C", "GIT_TERMINAL_PROMPT": "0"]
        for (directory, text) in [(a, "base-a\n"), (b, "base-b\n")] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            _ = try git(["init", "-q", "--initial-branch=fixture"], at: directory)
            try Data(text.utf8).write(to: directory.appendingPathComponent("tracked.txt"))
            _ = try git(["add", "--", "tracked.txt"], at: directory)
            _ = try git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "fixture"], at: directory)
        }
    }
    deinit { try? FileManager.default.removeItem(at: root) }
    @discardableResult func git(_ arguments: [String], at directory: URL? = nil) throws -> Data {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments; process.environment = environment
        process.currentDirectoryURL = directory ?? a
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe; process.standardError = pipe
        defer { try? pipe.fileHandleForReading.close(); try? pipe.fileHandleForWriting.close() }
        try process.run(); try pipe.fileHandleForWriting.close()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw FixtureFailure.command(process.terminationStatus) }
        return output
    }
    func script(_ source: String) throws -> URL {
        let url = root.appendingPathComponent("controlled child " + UUID().uuidString)
        try Data(("#!/usr/bin/python3\n" + source + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }
    func conflictingEnvironments() -> [[String: String]] {
        let overrides = ["GIT_DIR": b.appendingPathComponent(".git").path, "GIT_WORK_TREE": b.path,
            "GIT_COMMON_DIR": b.appendingPathComponent(".git").path, "GIT_INDEX_FILE": b.appendingPathComponent(".git/index").path,
            "GIT_OBJECT_DIRECTORY": b.appendingPathComponent(".git/objects").path,
            "GIT_ALTERNATE_OBJECT_DIRECTORIES": b.appendingPathComponent(".git/objects").path,
            "GIT_NAMESPACE": "foreign", "GIT_CONFIG_PARAMETERS": "'core.worktree'='\(b.path)'"]
        let inline = ["GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "core.worktree", "GIT_CONFIG_VALUE_0": b.path]
        var variants = overrides.map { [$0.key: $0.value] }
        variants.append(inline)
        variants.append(overrides.merging(inline) { _, new in new })
        return variants.map { environment.merging($0) { _, new in new } }
    }
    func fingerprintB() throws -> [Data] {
        try [Data(contentsOf: b.appendingPathComponent("tracked.txt")),
             Data(contentsOf: b.appendingPathComponent(".git/index")), git(["show-ref"], at: b)]
    }
    enum FixtureFailure: Error { case command(Int32) }
}
#endif
