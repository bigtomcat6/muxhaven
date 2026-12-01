import Foundation
import Testing

@Suite(HeavyTestWork())
struct HookPackagingTests {
    @Test func hookDependencyClosureExcludesHostAndTerminalUI() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        // A nested SwiftPM invocation must not wait for the parent test command's build lock.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("mh-package-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        process.arguments = ["swift", "package", "--scratch-path", scratch.path, "dump-package"]
        process.currentDirectoryURL = root
        process.standardOutput = output
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        let manifest = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let targets = try #require(manifest["targets"] as? [[String: Any]])

        func dependencies(of name: String) throws -> Set<String> {
            let target = try #require(targets.first { $0["name"] as? String == name })
            let dependencies = try #require(target["dependencies"] as? [[String: Any]])
            return try Set(dependencies.map { dependency in
                // External products remain named, so they cannot silently disappear from this check.
                let reference = try #require((dependency["byName"] ?? dependency["target"] ?? dependency["product"]) as? [Any])
                return try #require(reference.first as? String)
            })
        }

        #expect(try dependencies(of: "MuxHavenHook") == ["MuxHavenIngress", "MuxHavenCore"])
        #expect(try dependencies(of: "MuxHavenIngress") == ["MuxHavenCore"])
        #expect(try dependencies(of: "MuxHavenCore").isEmpty)
        #expect(try dependencies(of: "MuxHavenHost").contains("MuxHavenIngress"))
    }
}
