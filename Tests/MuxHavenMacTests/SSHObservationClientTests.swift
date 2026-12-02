#if os(macOS)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenMac

struct SSHObservationClientTests {
    @Test func argumentsRejectOptionAndShellInjection() throws {
        for alias in ["-oProxyCommand=bad", "mac m4", "mac;id", "user@host", "host\n", ""] {
            #expect(throws: SSHObservationClientError.invalidConfiguration) {
                try SSHObservationClient.arguments(alias: alias, helper: "/helper")
            }
        }
        for helper in ["relative", "/helper\ncommand", "/helper\0"] {
            #expect(throws: SSHObservationClientError.invalidConfiguration) {
                try SSHObservationClient.arguments(alias: "mac-m4", helper: helper)
            }
        }
        let args = try SSHObservationClient.arguments(alias: "mac-m4", helper: "/a b/'$(touch nope);")
        #expect(args == ["-T", "-o", "BatchMode=yes", "-o", "ForwardAgent=no", "-o", "ClearAllForwardings=yes",
                         "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ForkAfterAuthentication=no", "-o", "PermitLocalCommand=no",
                         "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=8", "--", "mac-m4", "exec '/a b/'\\''$(touch nope);'"])
    }

    /// The fixture's deadline also covers Python startup. Tests that are not
    /// about the deadline use the production transport budget; the slow-frame
    /// case passes its own short deadline explicitly.
    private func fixture(_ action: String, timeout: TimeInterval = 8) -> SSHObservationClient {
        let script = """
        import sys,struct,json,time
        n=struct.unpack('>I',sys.stdin.buffer.read(4))[0]
        q=json.loads(sys.stdin.buffer.read(n))
        r={'version':1,'id':q['id'],'generation':q.get('generation'),'body':{'sessions':[]}}
        \(action)
        """
        return SSHObservationClient(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-c", script], timeout: timeout)
    }

    @Test func framedExchangeUsesSharedCorrelation() async throws {
        let client = fixture("b=json.dumps(r).encode(); sys.stdout.buffer.write(struct.pack('>I',len(b))+b); sys.stdout.buffer.flush()")
        defer { client.close() }
        let request = SSHObservationRequest.list(generation: UUID())
        let response = try await client.exchange(request)
        #expect(response.id == request.id)
        #expect(response.body == .sessions([]))
    }

    @Test func rejectsWrongIDAndGeneration() async {
        for mutation in ["r['id']='00000000-0000-0000-0000-000000000000'", "r['generation']='00000000-0000-0000-0000-000000000000'"] {
            let client = fixture(mutation + "; b=json.dumps(r).encode(); sys.stdout.buffer.write(struct.pack('>I',len(b))+b); sys.stdout.buffer.flush()")
            defer { client.close() }
            await #expect(throws: (any Error).self) { try await client.exchange(.list(generation: UUID())) }
        }
    }

    @Test func concurrentCallersStillExchangeOneFrameAtATime() async throws {
        let script = """
        import sys,struct,json
        for _ in range(2):
            n=struct.unpack('>I',sys.stdin.buffer.read(4))[0]
            q=json.loads(sys.stdin.buffer.read(n))
            b=json.dumps({'version':1,'id':q['id'],'generation':q['generation'],'body':{'sessions':[]}}).encode()
            f=struct.pack('>I',len(b))+b
            for part in [f[:1],f[1:8],f[8:]]:
                sys.stdout.buffer.write(part)
                sys.stdout.buffer.flush()
        """
        let client = SSHObservationClient(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-c", script])
        defer { client.close() }
        let a = SSHObservationRequest.list(generation: UUID()), b = SSHObservationRequest.list(generation: UUID())
        async let first = client.exchange(a)
        async let second = client.exchange(b)
        let replies = try await (first, second)
        #expect(replies.0.id == a.id && replies.1.id == b.id)
    }

    @Test func boundsOversizedTruncatedAndSlowFrames() async {
        for (action, expected) in [
            ("sys.stdout.buffer.write(struct.pack('>I',1048577)); sys.stdout.buffer.flush()", "oversized"),
            ("sys.stdout.buffer.write(struct.pack('>I',20)+b'{}'); sys.stdout.buffer.flush()", "truncated"),
            ("sys.stdout.buffer.write(b'\\x00'); sys.stdout.buffer.flush(); time.sleep(5)", "slow")
        ] {
            // The client starts the fixture inside `exchange`, so Python's startup
            // consumes the exchange deadline. Only the slow-frame case is testing
            // that deadline; the frame-bound cases keep a hang guard and must still
            // finish inside the end-to-end bound below.
            let timeout: TimeInterval = expected == "slow" ? 0.3 : 5
            let client = fixture(action, timeout: timeout)
            defer { client.close() }
            let start = ContinuousClock.now
            if expected == "oversized" {
                await #expect(throws: SSHObservationWireError.messageTooLarge(1_048_577)) {
                    try await client.exchange(.list(generation: UUID()))
                }
            } else {
                await #expect(throws: expected == "slow" ? SSHObservationClientError.timedOut : .disconnected) {
                    try await client.exchange(.list(generation: UUID()))
                }
            }
            #expect(ContinuousClock.now - start < .seconds(3))
        }
    }

    @Test func cancellationReleasesOwnedTransport() async throws {
        let client = fixture("time.sleep(30)", timeout: 30)
        let task = Task { try await client.exchange(.hello()) }
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(2))
        await #expect(throws: (any Error).self) { try await client.exchange(.hello()) }
    }
}
#endif
