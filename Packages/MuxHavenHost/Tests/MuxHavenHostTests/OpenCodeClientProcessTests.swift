#if canImport(Darwin)
import Foundation
import Testing
import Darwin
@testable import MuxHavenHost

@Suite(.timeLimit(.minutes(1)))
struct OpenCodeClientProcessTests {
    @Test func peerIdentityComesFromKernel() throws {
        var pair: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { close(pair[0]); close(pair[1]) }
        #expect(try OpenCodeClientProcess.identity(ofPeer: pair[0]) == OpenCodeClientProcess.identity(of: getpid()))
    }
    @Test func reusedPIDCannotBindOrTriggerRelease() throws {
        let stale = OpenCodeServiceClientIdentity(pid: getpid(), startedSeconds: 0, startedMicroseconds: 0)
        #expect(throws: (any Error).self) { try OpenCodeClientProcess.observeExit(of: stale, onExit: {}) }
    }
    @Test func exitObserverDoesNotReapBorrowedChild() async throws {
        let child = Process(); child.executableURL = URL(fileURLWithPath: "/bin/sleep"); child.arguments = ["30"]
        try child.run()
        let stream = AsyncStream<Bool>.makeStream()
        do {
            let identity = try OpenCodeClientProcess.identity(of: child.processIdentifier)
            let watcher = try OpenCodeClientProcess.observeExit(of: identity) { stream.continuation.yield(true) }
            child.terminate(); child.waitUntilExit()
            var iterator = stream.stream.makeAsyncIterator()
            #expect(await iterator.next() == true)
            watcher.cancel(); stream.continuation.finish()
        } catch { if child.isRunning { child.terminate() }; child.waitUntilExit(); throw error }
    }
}
#endif
