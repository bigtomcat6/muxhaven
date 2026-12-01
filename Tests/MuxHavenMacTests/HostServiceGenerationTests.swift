#if os(macOS)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost
@testable import MuxHavenHostService

struct HostServiceGenerationTests {
    @Test func serviceConstructionUsesOneExecutingGenerationThroughRPCAndRegistry() async throws {
        // Keep real Unix socket paths short; all stores and endpoints are disposable.
        let base = URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath()
            .appendingPathComponent("sg-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        let store = try SessionStore(directory: base.appendingPathComponent("catalogue"), managed: true)
        let directory = try HostDirectoryStore(directory: base.appendingPathComponent("directory"))
        let build = try HostBuildKey(rawValue: String(repeating: "a", count: 64))
        let generation = UUID()
        let policy = ManagedHostPolicy(directory: directory, build: build,
            reference: .init(hostID: store.hostID, generation: generation))
        let host = try MuxHavenHostService.makeHost(configuration: .init(runtimeBase: base),
            store: store, generation: generation, launchPreferences: nil, policy: policy)
        let paths = try HostServicePaths(namespace: "generation-test", base: base)
        let server = HostRPCServer(host: host, paths: paths)
        do {
            let local = await host.local
            #expect(try await local.serviceHostGeneration() == generation)
            let registry = try #require(await local.openCodeServicesForTesting())
            #expect(await registry.hostGeneration == generation)
            #expect(host.generation == policy.reference.generation)
            #expect(host.hostID == policy.reference.hostID)
            #expect(await host.runtimeInfo()?.generation == generation)
            try server.start()
            let channel = try HostRPCChannel(paths: paths)
            defer { channel.close() }
            let response = try await channel.request(.init(operation: .hello(HostHello.version)))
            guard case .hello(let hello) = response.body else {
                Issue.record("Expected the actual service owner's hello")
                channel.close(); server.stop(); await host.shutdown(); return
            }
            #expect(hello.generation == generation && hello.hostID == store.hostID)
            let stale = try await channel.request(.init(generation: UUID(), operation: .list))
            guard case .failure = stale.body else {
                Issue.record("A previous Host generation must be rejected")
                channel.close(); server.stop(); await host.shutdown(); return
            }
        } catch { server.stop(); await host.shutdown(); throw error }
        server.stop()
        await host.shutdown()
    }
}
#endif
