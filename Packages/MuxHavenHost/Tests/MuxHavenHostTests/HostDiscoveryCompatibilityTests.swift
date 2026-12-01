import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenHost

struct HostDiscoveryCompatibilityTests {
    @Test func legacyHelloPreservesConnectionsButRequiresExplicitDiscoveryUpgrade() throws {
        let data = Data("{\"version\":1,\"hostID\":\"11111111-1111-4111-8111-111111111111\",\"generation\":\"22222222-2222-4222-8222-222222222222\"}".utf8)
        let hello = try JSONDecoder().decode(HostHello.self, from: data)
        #expect(hello.version == 1)
        #expect(hello.discoveryRevision == nil)
        let shell = TerminalLaunchSpec(executable: "/bin/zsh", workingDirectory: "/tmp", title: "fixture", harness: .shell)
        try hello.validateDiscovery(.list)
        try hello.validateDiscovery(.create(shell))
        try hello.validateDiscovery(.attach(TerminalSessionID()))
        try hello.validateDiscovery(.input(TerminalSessionID(), UUID(), Data()))
        var agent = shell
        agent.startup = HarnessStartup(harness: .opencode)
        #expect(throws: TerminalHostError.self) { try hello.validateDiscovery(.create(agent)) }
        #expect(throws: TerminalHostError.self) { try hello.validateDiscovery(.recover(TerminalSessionID(), nil, nil, false)) }
    }

    @Test func legacyRepositoryCapabilityRejectsOnlyNewReads() throws {
        let data = Data("{\"version\":1,\"hostID\":\"11111111-1111-4111-8111-111111111111\",\"generation\":\"22222222-2222-4222-8222-222222222222\"}".utf8)
        let old = try JSONDecoder().decode(HostHello.self, from: data)
        #expect(old.repositoryRevision == nil)
        #expect(throws: RepositoryProblem.unsupported) { try old.validateRepository(.repositorySnapshot("/synthetic")) }
        #expect(throws: RepositoryProblem.unsupported) { try old.validateRepository(.repositoryDiff("/synthetic", "file", .unstaged)) }
        try old.validateRepository(.list)
        try old.validateRepository(.input(TerminalSessionID(), UUID(), Data()))
        let current = HostHello(version: 1, hostID: UUID(), generation: UUID(), repositoryRevision: 1)
        try current.validateRepository(.repositorySnapshot("/synthetic"))
        try current.validateRepository(.repositoryDiff("/synthetic", "file", .staged))
    }

    @Test func legacyHelloRemainsDecodableWithoutLifecycleCapabilities() throws {
        let data = Data("""
            {"version":1,"hostID":"11111111-1111-4111-8111-111111111111","generation":"22222222-2222-4222-8222-222222222222","discoveryRevision":1}
            """.utf8)
        let hello = try JSONDecoder().decode(HostHello.self, from: data)
        #expect(hello.hostLifecycleRevision == nil)
        #expect(hello.recordTransferRevision == nil)
        let shell = TerminalLaunchSpec(executable: "/bin/zsh", workingDirectory: "/tmp", title: "fixture", harness: .shell)
        try hello.validateDiscovery(.create(shell))
        try hello.validateDiscovery(.recover(TerminalSessionID(), nil, nil, false))

        let managed = HostHello(version: HostHello.version, hostID: UUID(), generation: UUID(),
                                hostLifecycleRevision: 1, recordTransferRevision: 1)
        let decoded = try JSONDecoder().decode(HostHello.self, from: JSONEncoder().encode(managed))
        #expect(decoded.hostLifecycleRevision == 1)
        #expect(decoded.recordTransferRevision == 1)

        let legacyInfo = HostRuntimeInfo(buildIdentity: nil)
        #expect(legacyInfo.hostLifecycleRevision == nil)
        #expect(legacyInfo.recordTransferRevision == nil)
        let currentInfo = HostRuntimeInfo(buildIdentity: nil, hostLifecycleRevision: 1,
                                          recordTransferRevision: 1)
        #expect(currentInfo.hostLifecycleRevision == 1)
        #expect(currentInfo.recordTransferRevision == 1)
    }

    @Test func currentHelloPermitsAutomaticLaunchAndRecovery() throws {
        let hello = HostHello(version: 1, hostID: UUID(), generation: UUID())
        let decoded = try JSONDecoder().decode(HostHello.self, from: JSONEncoder().encode(hello))
        let agent = TerminalLaunchSpec(executable: "/bin/zsh", workingDirectory: "/tmp", title: "fixture", harness: .shell,
                                       startup: HarnessStartup(harness: .codexCLI))
        try decoded.validateDiscovery(.create(agent))
        try decoded.validateDiscovery(.recover(TerminalSessionID(), nil, nil, false))
    }
}
