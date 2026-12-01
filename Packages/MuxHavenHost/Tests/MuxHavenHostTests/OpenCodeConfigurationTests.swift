import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenHost
#if canImport(Darwin)
import Darwin

struct OpenCodeConfigurationTests {
    @Test func validatesRegularFilesWithoutReadingContents() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("config-source-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("配置 a'b.jsonc")
        try Data("// unchanged synthetic bytes".utf8).write(to: file)
        try OpenCodeConfigurationFile.validate(path: file.path)
        let link = root.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        try OpenCodeConfigurationFile.validate(path: link.path)
        let fifo = root.appendingPathComponent("fifo.json")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        for bad in [root.path, root.appendingPathComponent("absent").path, fifo.path, "relative.json", file.path + "\0"] {
            #expect(throws: TerminalHostError.openCodeConfigurationUnavailable) { try OpenCodeConfigurationFile.validate(path: bad) }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        #expect(throws: TerminalHostError.openCodeConfigurationUnavailable) { try OpenCodeConfigurationFile.validate(path: file.path) }
    }

    @Test func invalidSelectedSourceDoesNotAllocateTerminal() async throws {
        let host = LocalTerminalHost()
        var spec = TerminalLaunchSpec.loginShell(workingDirectory: "/tmp")
        spec.startup = HarnessStartup(harness: .opencode)
        spec.openCodeConfiguration = OpenCodeConfigurationReference(name: "Missing", path: "/synthetic/missing.json")
        do { _ = try await host.create(spec); Issue.record("Invalid config should refuse launch") }
        catch { #expect(error as? TerminalHostError == .openCodeConfigurationUnavailable) }
        #expect(await host.sessions().isEmpty)
        await host.shutdown()
    }
}
#endif
