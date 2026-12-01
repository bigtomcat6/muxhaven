import Foundation
import Testing
@testable import MuxHavenHost

@Suite("Terminal launch spec")
struct TerminalLaunchSpecTests {
    @Test("The login shell is the account's shell, started as a login shell")
    func loginShellUsesAccountShell() {
        let spec = TerminalLaunchSpec.loginShell(workingDirectory: "/tmp")
        let name = URL(fileURLWithPath: spec.executable).lastPathComponent
        #expect(spec.executable.hasPrefix("/"))
        #expect(FileManager.default.isExecutableFile(atPath: spec.executable))
        #expect(spec.argv0 == "-" + name)
        #expect(spec.title == name)
        #expect(spec.harness == .shell)
        #expect(spec.workingDirectory == "/tmp")
        #expect(spec.columns == 80 && spec.rows == 24)
    }
}
