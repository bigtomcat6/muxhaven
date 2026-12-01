#if canImport(Darwin)
import Foundation
import Testing
import Darwin
import MuxHavenCore
@testable import MuxHavenIngress

struct OpenCodeServiceClientTests {
    @Test func unsafeSocketOrExpiredDeadlineFailsBeforeRequest() throws {
        let root = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.appendingPathComponent("sc-" + UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("g")
        try Data("not a socket".utf8).write(to: path)
        #expect(throws: (any Error).self) {
            try OpenCodeServiceClient.request(.init(operation: .cancel(UUID())), to: path, until: .now + .seconds(1))
        }
        #expect(throws: (any Error).self) {
            try OpenCodeServiceClient.request(.init(operation: .cancel(UUID())), to: path, until: .now - .seconds(1))
        }
    }
    @Test func replacedDirectoryCannotReceiveAuthorizationOrEnvironment() throws {
        let base = try PrivateRuntimeDirectory.prepare(at: URL(fileURLWithPath: "/tmp").appendingPathComponent("broker-race-" + UUID().uuidString.prefix(8)))
        let root = try PrivateRuntimeDirectory.prepare(at: base.appendingPathComponent("original")), displaced = base.appendingPathComponent("displaced")
        let path = root.appendingPathComponent("g")
        func listener(_ path: URL) throws -> Int32 {
            let fd = try IngressSocket.make(); var address = try IngressSocket.address(path)
            let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
            guard bound == 0, chmod(path.path, 0o600) == 0, listen(fd, 4) == 0 else { close(fd); throw StatusIngressError.socketFailure(errno) }
            return fd
        }
        let original = try listener(path); var replacement: Int32 = -1
        defer { close(original); if replacement >= 0 { close(replacement) }; try? FileManager.default.removeItem(at: base) }
        let acquire = OpenCodeServiceAcquire(hostGeneration: UUID(), launch: .init(terminalID: TerminalSessionID(), bridgeID: UUID()),
            authorization: UUID(), executablePath: "/synthetic/opencode", reportedVersion: "2.2.0", workingDirectory: base.path,
            environment: ["HOME":base.path,"SYNTHETIC_SECRET":"fixture-only"])
        #expect(throws: StatusIngressError.unsafeDirectory) {
            try OpenCodeServiceClient.request(.init(operation: .acquire(acquire)), to: path, until: .now + .seconds(30), beforeConnect: {
                try FileManager.default.moveItem(at: root, to: displaced)
                _ = try PrivateRuntimeDirectory.prepare(at: root)
                replacement = try listener(path)
            })
        }
        let peer = accept(replacement, nil, nil)
        try #require(peer >= 0)
        defer { close(peer) }
        // The accepted peer inherits O_NONBLOCK, and a process being spawned elsewhere in this test
        // run can briefly hold a copy of the closed client descriptor, delaying EOF. Both EOF and any
        // leaked bytes make the peer readable.
        var ready = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
        #expect(poll(&ready, 1, 30_000) == 1)
        var buffer = [UInt8](repeating: 0, count: 4096)
        let received = recv(peer, &buffer, buffer.count, 0)
        #expect(received == 0, "No authorization or environment bytes may reach a replacement socket")
    }
    @Test func authorizationIsPinnedPrivateFile() throws {
        let root = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.appendingPathComponent("sa-" + UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try IngressDirectory(root, create: false)
        let auth = OpenCodeServiceAuthorization(hostGeneration: UUID(), token: UUID())
        let file = root.appendingPathComponent("opencode-service-auth.json")
        try directory.writePrivateFile(.init(url: file, contents: JSONEncoder().encode(auth)), until: .now + .seconds(1))
        #expect(try OpenCodeServiceClient.authorization(in: directory, until: .now + .seconds(1)) == auth)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(throws: (any Error).self) { try OpenCodeServiceClient.authorization(in: directory, until: .now + .seconds(1)) }
    }
}
#endif
