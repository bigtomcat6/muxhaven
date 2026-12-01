#if canImport(Darwin)
import Foundation
import MuxHavenCore
@testable import MuxHavenHost
import Testing

@Suite(.serialized)
struct ClaudePermissionRPCTests {
    private func makeHost() throws -> (LocalTerminalHost, PersistentTerminalHost, HostServicePaths, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-claude-permission-rpc-boundary-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let storeDirectory = root.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let local = LocalTerminalHost()
        let host = try PersistentTerminalHost(
            local: local, store: SessionStore(directory: storeDirectory))
        let paths = try HostServicePaths(namespace: "test." + UUID().uuidString,
                                         base: URL(fileURLWithPath: "/private/tmp"))
        return (local, host, paths, root)
    }

    @Test func unauthenticatedWatchNeverSeesPromptDetail() async throws {
        let (local, host, paths, root) = try makeHost()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = HostRPCServer(host: host, paths: paths,
                                   permissionPeerVerifier: { _ in false })
        try server.start()
        let channel = try HostRPCChannel(paths: paths)
        _ = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
        let response = try await channel.request(HostRequest(
            generation: host.generation,
            operation: .watchClaudePermission(TerminalSessionID(), UUID(), 1)))
        guard case .failure = response.body else {
            Issue.record("An unauthenticated peer received a permission watch")
            channel.close(); server.stop(); await host.shutdown()
            return
        }
        channel.close()
        #expect(await server.stopAndJoinForTesting())
        await local.shutdown()
        await host.shutdown()
    }

    @Test func expiredPermissionRPCIsRefusedBeforeRedeem() async throws {
        let (local, host, paths, root) = try makeHost()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = HostRPCServer(host: host, paths: paths,
                                   permissionPeerVerifier: { _ in true })
        try server.start()
        let channel = try HostRPCChannel(paths: paths)
        _ = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
        let response = try await channel.request(HostRequest(
            generation: host.generation,
            issuedAt: Date().addingTimeInterval(-130),
            operation: .answerClaudePermission(
                TerminalSessionID(), UUID(), UUID(), UUID(),
                ClaudePermissionDecision.allow, 1)))
        guard case .failure = response.body else {
            Issue.record("An expired permission verdict was redeemed")
            channel.close(); server.stop(); await host.shutdown()
            return
        }
        channel.close()
        #expect(await server.stopAndJoinForTesting())
        await local.shutdown()
        await host.shutdown()
    }
}
#endif
