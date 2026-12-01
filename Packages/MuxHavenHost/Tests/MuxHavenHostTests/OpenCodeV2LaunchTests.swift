import Foundation
import Testing
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

struct OpenCodeV2LaunchTests {
    @Test(arguments: ["2.2.1", "2.2.5", "2.2.7", "2.2.99"])
    func olderHostRejectsNew22RecoveryBeforeWireTransmission(version: String) throws {
        let hello = HostHello(version: 1, hostID: UUID(), generation: UUID(), openCodeLaunchRevision: 3,
            openCodeSharedServiceRevision: 1)
        var context = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home")
        context.profile = .v2_1_4; context.reportedVersion = version
        let target = OpenCodeResumeContext(sessionID: HarnessSessionID("ses-root"), launch: context)
        #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            try hello.validateDiscovery(.recover(TerminalSessionID(), nil, target, false))
        }
        let current = HostHello(version: 1, hostID: UUID(), generation: UUID(), openCodeLaunchRevision: 4,
            openCodeSharedServiceRevision: 1)
        try current.validateDiscovery(.recover(TerminalSessionID(), nil, target, false))
    }

    @Test(arguments: ["2.3.0", "2.3.99"])
    func revision4HostRejectsStable23LaunchAndRecoveryUntilRevision5(version: String) throws {
        let older = HostHello(version: 1, hostID: UUID(), generation: UUID(), openCodeLaunchRevision: 4,
            openCodeSharedServiceRevision: 1)
        var context = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home")
        context.profile = .v2_1_4; context.reportedVersion = version
        let target = OpenCodeResumeContext(sessionID: HarnessSessionID("ses-root"), launch: context)
        #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            try older.validateOpenCodeLaunch(required: true, providerVersion: version)
        }
        #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            try older.validateDiscovery(.recover(TerminalSessionID(), nil, target, false))
        }
        let current = HostHello(version: 1, hostID: UUID(), generation: UUID(), openCodeLaunchRevision: 5,
            openCodeSharedServiceRevision: 1)
        try current.validateOpenCodeLaunch(required: true, providerVersion: version)
        try current.validateDiscovery(.recover(TerminalSessionID(), nil, target, false))
    }

    @Test(arguments: ["2.4.0", "2.4.99"])
    func revision5HostRejectsStable24LaunchAndRecoveryUntilRevision6(version: String) throws {
        let older = HostHello(version: 1, hostID: UUID(), generation: UUID(), openCodeLaunchRevision: 5,
            openCodeSharedServiceRevision: 1)
        var context = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home")
        context.profile = .v2_1_4; context.reportedVersion = version
        let target = OpenCodeResumeContext(sessionID: HarnessSessionID("ses-root"), launch: context)
        #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            try older.validateOpenCodeLaunch(required: true, providerVersion: version)
        }
        #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            try older.validateDiscovery(.recover(TerminalSessionID(), nil, target, false))
        }
        let current = HostHello(version: 1, hostID: UUID(), generation: UUID(), openCodeLaunchRevision: 6,
            openCodeSharedServiceRevision: 1)
        try current.validateOpenCodeLaunch(required: true, providerVersion: version)
        try current.validateDiscovery(.recover(TerminalSessionID(), nil, target, false))
    }

    @Test(arguments: ["2.2.0", "2.2.5", "2.2.7", "2.2.99"])
    func supported22LaunchUsesSharedPreparationAndAttributedV2Status(version: String) throws {
        let profile = OpenCodeLaunchProfile.v2_1_4
        let root = URL(fileURLWithPath: "/tmp/synthetic-v220")
        var context = HarnessLaunchContext(runtimeDirectory: root, statusSocket: root.appendingPathComponent("status"),
            hookExecutable: root.appendingPathComponent("hook"), harnessExecutable: "/tmp/opencode")
        context.openCodeProfile = profile
        context.environment = ["HOME":root.path]
        let launch = try OpenCodeAdapter.launch(terminalID: TerminalSessionID(), context: context)
        #expect(launch.arguments.isEmpty)
        #expect(launch.environment["OPENCODE_CLI_CONFIG_CONTENT"] != nil)
        #expect(launch.pluginDirectory != nil)
        var provenance = OpenCodeLaunchContext(workingDirectory: root.path, home: root.path)
        provenance.profile = profile; provenance.reportedVersion = version; provenance.bridgeID = UUID()
        let queue = DispatchQueue(label: "v220-launch-test")
        queue.sync {
            let router = TerminalStatusRouter(queue: queue)
            router.receive(.openCodeStartV2(context: provenance), at: Date())
            #expect(router.openCodeLaunchContext?.profile == profile)
            #expect(router.effectiveHarness == .opencode)
            router.terminalEnded()
        }
    }

    @Test func olderHostRejects220RecoveryBeforeWireTransmission() throws {
        let hello = HostHello(version: 1, hostID: UUID(), generation: UUID(), openCodeLaunchRevision: 2)
        var context = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home")
        context.profile = .v2_1_4; context.reportedVersion = "2.2.0"
        let target = OpenCodeResumeContext(sessionID: HarnessSessionID("ses-root"), launch: context)
        #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            try hello.validateDiscovery(.recover(TerminalSessionID(), nil, target, false))
        }
        context.reportedVersion = "2.1.4"
        let legacy = OpenCodeResumeContext(sessionID: HarnessSessionID("ses-root"), launch: context)
        #expect(throws: (any Error).self) { try hello.validateDiscovery(.recover(TerminalSessionID(), nil, legacy, false)) }
        #expect(throws: (any Error).self) { try hello.validateOpenCodeLaunch(required: true) }
    }

    @Test func v2LaunchHasNoLegacyPort() throws {
        let root = URL(fileURLWithPath: "/tmp/synthetic-v2")
        var context = HarnessLaunchContext(runtimeDirectory: root, statusSocket: root.appendingPathComponent("status"), hookExecutable: root.appendingPathComponent("hook"), harnessExecutable: "/tmp/opencode")
        context.openCodeProfile = .v2_1_4
        context.environment = ["HOME":root.path]
        let launch = try OpenCodeAdapter.launch(terminalID: TerminalSessionID(), context: context)
        #expect(launch.arguments.isEmpty)
        #expect(launch.environment["OPENCODE_CLI_CONFIG_CONTENT"] != nil)
        #expect(!launch.arguments.contains("--port"))
        #expect(launch.pluginDirectory != nil)
        var provenance = OpenCodeLaunchContext(workingDirectory: root.path, home: root.path)
        provenance.profile = .v2_1_4; provenance.reportedVersion = "2.1.4"; provenance.bridgeID = UUID()
        let event = ShellIntegrationEvent.openCodeStartV2(context: provenance)
        #expect(try JSONDecoder().decode(ShellIntegrationEvent.self, from: JSONEncoder().encode(event)) == event)
        let queue = DispatchQueue(label: "v2-launch-test")
        queue.sync {
            let router = TerminalStatusRouter(queue: queue)
            router.receive(event, at: Date())
            #expect(router.openCodeLaunchContext?.profile == .v2_1_4)
            #expect(router.effectiveHarness == .opencode)
            router.terminalEnded()
        }
    }

    @Test func oldHostRefusesManagedCreateBeforePTY() throws {
        let old = HostHello(version: 1, hostID: UUID(), generation: UUID(), openCodeLaunchRevision: 3)
        #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.sharedServiceUnavailable.rawValue)) {
            try old.validateOpenCodeLaunch(required: true)
        }
        try old.validateOpenCodeLaunch(required: false)
        try old.validateOpenCodeLaunch(required: true, providerVersion: "1.19.4")
        let current = HostHello(version: 1, hostID: UUID(), generation: UUID(), openCodeLaunchRevision: 3, openCodeSharedServiceRevision: 1)
        try current.validateOpenCodeLaunch(required: true)
    }

    @Test func shellClassificationConsumesValuesAndRejectsOtherModes() {
        for argv in [[], ["serve-project"], ["--prompt", "serve"], ["--session", "ses1"]] as [[String]] {
            #expect(OpenCodeInvocation.isManagedTUI(argv))
        }
        for argv in [["--standalone"], ["serve"], ["run", "prompt"], ["--help"], ["--version"], ["--server", "http://localhost"], ["--unknown"], ["--directory", "serve"], ["--prompt"], ["a", "b"]] {
            #expect(!OpenCodeInvocation.isManagedTUI(argv))
        }
    }

    @Test func oldHelloAllowsExistingOperationsAndGatesManagedOpenCode() throws {
        let data = Data("{\"version\":1,\"hostID\":\"\(UUID())\",\"generation\":\"\(UUID())\",\"discoveryRevision\":1}".utf8)
        let hello = try JSONDecoder().decode(HostHello.self, from: data)
        #expect(hello.openCodeLaunchRevision == nil)
        #expect(hello.openCodeSharedServiceRevision == nil)
        #expect(throws: (any Error).self) { try hello.validateOpenCodeLaunch(required: true) }
        try hello.validateOpenCodeLaunch(required: false)
        for operation in [HostRequest.Operation.list, .attach(TerminalSessionID()), .detach(UUID()), .resize(TerminalSessionID(), UUID(), 80, 24)] {
            try hello.validateDiscovery(operation)
        }
        #expect(HostRuntimeInfo(buildIdentity: nil).openCodeLaunchRevision == nil)
    }
}
