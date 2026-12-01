import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#endif
import MuxHavenCore
@testable import MuxHavenIngress

struct OpenCodeVersionProbeTests {
    @Test(arguments: ["2.2.1", "2.2.5", "2.2.6", "2.2.7", "2.2.99", "2.3.0", "2.3.99",
                      "2.4.0", "2.4.99", "opencode v2.2.5\n"])
    func recognizesStable22Through24WithCompatibleLaunchProfile(output: String) throws {
        let runtime = OpenCodeRuntime.classify(executable: URL(fileURLWithPath: "/tmp/opencode"), versionOutput: output)
        let profile = try #require(runtime.profile)
        #expect(profile == .v2_1_4)
        #expect(profile.accepts(runtime.version))
    }

    @Test(arguments: ["2.2.7", "2.3.0", "2.3.99", "2.4.0", "2.4.99"])
    func retainsStableVersionForSharedServiceAdmission(version: String) {
        let runtime = OpenCodeRuntime.classify(executable: URL(fileURLWithPath: "/tmp/opencode"), versionOutput: version)
        #expect(runtime.profile == .v2_1_4)
        #expect(runtime.version == version)
    }

    @Test func recognizesVerified220WithoutAdmittingOtherV2Releases() {
        let binary = URL(fileURLWithPath: "/tmp/native opencode")
        for output in ["2.2.0", "opencode v2.2.0\n"] {
            let runtime = OpenCodeRuntime.classify(executable: binary, versionOutput: output)
            #expect(runtime.profile == .v2_1_4)
            #expect(runtime.version == "2.2.0")
        }
        for output in ["2.2.5-beta", "2.2.5+build", "2.2.0-beta", "2.3.0-beta", "2.3.0+build",
                       "2.4.0-rc.1", "2.4.0+build.7", "2.5.0", "2.10.0", "2.2.0\n2.1.4"] {
            #expect(OpenCodeRuntime.classify(executable: binary, versionOutput: output).profile == nil)
        }
    }

    @Test func verified220ContextRemainsDecodableByAnOlderClient() throws {
        enum LegacyProfile: String, Decodable { case v1, v2_1_4 }
        struct LegacyContext: Decodable { let profile: LegacyProfile; let reportedVersion: String }
        let runtime = OpenCodeRuntime.classify(executable: URL(fileURLWithPath: "/tmp/native"), versionOutput: "2.2.0")
        var context = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home")
        context.profile = runtime.profile; context.reportedVersion = runtime.version
        let legacy = try JSONDecoder().decode(LegacyContext.self, from: JSONEncoder().encode(context))
        #expect(legacy.profile == .v2_1_4)
        #expect(legacy.reportedVersion == "2.2.0")
    }

    @Test func classify225PreservesVersionAndIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = root.appendingPathComponent("opencode")
        try Data("#!/bin/sh\nprintf '2.2.5\\n'\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        // The exact report survives classification and the probe's retained executable identity.
        let runtime = try OpenCodeVersionProbe.read(executable: binary, environment: ["HOME": root.path],
            workingDirectory: root.path, until: .now + .seconds(2))
        #expect(runtime.version == "2.2.5")
        #expect(runtime.profile == .v2_1_4)
        #expect(runtime.executable == binary)
        try runtime.validateExecutable()
        // A malformed answer is unsupported, never coerced to an admitted release.
        for output in ["2.2.5-beta", "v2.2.5", "2.2.5\n2.2.0", "opencode 2.2.50"] {
            let classified = OpenCodeRuntime.classify(executable: binary, versionOutput: output)
            // A prerelease/prefixed/ambiguous answer yields no native-support attribution.
            #expect(!OpenCodeConversationCompatibility.supports(classified.version))
        }
        // Older TUI versions remain decodable and classified; they are not native support.
        for version in ["2.1.4", "2.2.0"] {
            let classified = OpenCodeRuntime.classify(executable: binary, versionOutput: version)
            #expect(classified.profile == .v2_1_4)
            #expect(!OpenCodeConversationCompatibility.supports(classified.version))
        }
    }

    @Test func classifiesPinnedAndLegacyVersions() {
        let binary = URL(fileURLWithPath: "/tmp/native opencode")
        for version in ["1.19.3", "1.19.4", "opencode v1.20.0"] {
            #expect(OpenCodeRuntime.classify(executable: binary, versionOutput: version + "\n").profile == .v1)
        }
        for version in ["2.1.4", "opencode v2.1.4"] {
            #expect(OpenCodeRuntime.classify(executable: binary, versionOutput: version + "\n").profile == .v2_1_4)
        }
        for version in ["2.1.5", "2.1.4-beta", "0.0.0-beta-19507", "2.1.4\n1.19.4", "error 2.1.4", String(repeating: "x", count: 16_385)] {
            #expect(OpenCodeRuntime.classify(executable: binary, versionOutput: version).profile == nil)
        }
    }

    @Test func cancellationReapsOnlyTheOwnedProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = root.appendingPathComponent("probe"), marker = root.appendingPathComponent("pid")
        try (Data("#!/bin/sh".utf8) + Data("\nprintf '%s' \"$$\" > \"$MARKER\"\nexec /bin/sleep 10\n".utf8)).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions:0o700], ofItemAtPath: binary.path)
        let task = Task.detached { try OpenCodeVersionProbe.read(executable: binary, environment: ["MARKER":marker.path], workingDirectory: root.path, until: .now + .seconds(2)) }
        for _ in 0..<100 { if FileManager.default.fileExists(atPath: marker.path) { break }; try await Task.sleep(for: .milliseconds(5)) }
        let pid = try #require(Int32(try String(contentsOf: marker, encoding: .utf8)))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test func executableReplacementInvalidatesVersionEvidence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = root.appendingPathComponent("probe")
        let script = #"""
        #!/bin/sh
        /bin/cp "$0" "$0.new"
        /bin/mv "$0.new" "$0"
        printf '2.1.4\n'
        """#
        try Data(script.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions:0o700], ofItemAtPath: binary.path)
        #expect(throws: OpenCodeVersionProbe.Failure.invalidExecutable) {
            try OpenCodeVersionProbe.read(executable: binary, environment: [:], workingDirectory: root.path, until: .now + .seconds(2))
        }
    }

    @Test func retainedProbeIdentityRejectsLaterReplacement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = root.appendingPathComponent("native")
        try Data("#!/bin/sh\nprintf '2.1.4\\n'\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let runtime = try OpenCodeVersionProbe.read(executable: binary, environment: [:], workingDirectory: root.path, until: .now + .seconds(2))
        try runtime.validateExecutable()
        try Data("#!/bin/sh\nprintf changed\n".utf8).write(to: binary, options: .atomic)
        #expect(throws: OpenCodeVersionProbe.Failure.invalidExecutable) { try runtime.validateExecutable() }
    }

    @Test func probesExactExecutableAndBoundsOutputAndTime() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = root.appendingPathComponent("native '中文'")
        func script(_ body: String) throws {
            try Data(("#!/bin/sh\n" + body).utf8).write(to: binary)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        }
        try script(#"[ "$#" = 1 ] && [ "$1" = --version ] && [ "$MARKER" = exact ] || exit 8"# + "\nprintf '2.1.4\\n'\n")
        let runtime = try OpenCodeVersionProbe.read(executable: binary, environment: ["MARKER": "exact"], workingDirectory: root.path, until: .now + .seconds(2))
        #expect(runtime.profile == .v2_1_4)
        try script("exec /bin/sleep 10\n")
        let start = ContinuousClock.now
        #expect(throws: (any Error).self) {
            try OpenCodeVersionProbe.read(executable: binary, environment: [:], workingDirectory: root.path, until: .now + .milliseconds(60))
        }
        #expect(start.duration(to: .now) < .seconds(1))
        try script("/usr/bin/head -c 17000 /dev/zero\n")
        #expect(throws: (any Error).self) {
            try OpenCodeVersionProbe.read(executable: binary, environment: [:], workingDirectory: root.path, until: .now + .seconds(2))
        }
    }
}
