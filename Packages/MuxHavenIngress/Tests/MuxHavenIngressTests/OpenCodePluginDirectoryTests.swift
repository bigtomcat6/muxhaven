import Foundation
import Testing
@testable import MuxHavenIngress

struct OpenCodePluginDirectoryTests {
    enum FixtureError: Error { case stop }
    @Test func replacementFileSurvivesPartialCleanup() throws {
        let root = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try IngressDirectory(root, create: false)
        let artifact = OpenCodePluginDirectory(url: root.appendingPathComponent("opencode-tui-" + UUID().uuidString), source: Data("original".utf8))
        #expect(throws: FixtureError.self) {
            try directory.writeOpenCodePlugin(artifact, until: .now + .seconds(1), afterWriting: {
                let entry = artifact.url.appendingPathComponent("tui.js")
                let replacement = artifact.url.appendingPathComponent("replacement")
                try Data("replacement".utf8).write(to: replacement)
                try FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath: replacement.path)
                try FileManager.default.removeItem(at: entry)
                try FileManager.default.moveItem(at: replacement, to: entry)
                throw FixtureError.stop
            })
        }
        #expect(try String(contentsOf: artifact.url.appendingPathComponent("tui.js"), encoding: .utf8) == "replacement")
    }

    @Test func substitutedDirectoryIsNeverCleaned() throws {
        let root = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try IngressDirectory(root, create: false)
        let artifact = OpenCodePluginDirectory(url: root.appendingPathComponent("opencode-tui-" + UUID().uuidString), source: Data("original".utf8))
        #expect(throws: (any Error).self) {
            try directory.writeOpenCodePlugin(artifact, until: .now + .seconds(1), afterWriting: {
                try FileManager.default.moveItem(at: artifact.url, to: root.appendingPathComponent("retired"))
                try FileManager.default.createDirectory(at: artifact.url, withIntermediateDirectories: false, attributes: [.posixPermissions:0o700])
                try Data("replacement".utf8).write(to: artifact.url.appendingPathComponent("tui.js"))
            })
        }
        #expect(try String(contentsOf: artifact.url.appendingPathComponent("tui.js"), encoding: .utf8) == "replacement")
    }
}
