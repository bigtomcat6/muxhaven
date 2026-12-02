import Dispatch
import Foundation
import MuxHavenCore
import SwiftTerm
import Testing
@testable import MuxHavenHost

@Suite(.serialized)
struct HostedTerminalInputTraceTests {
    @Test(arguments: [0, 1])
    func channelErrorUsesTheActualWrittenByteCount(written: Int) async throws {
        let terminal = try HostedTerminal(spec: TerminalLaunchSpec(
            executable: "/bin/cat", workingDirectory: "/tmp", title: "Write result", harness: .shell),
            write: { _, completion in
                let error = LocalProcessError.writeFailed(code: EIO, bytesWritten: written)
                completion(.failure(error))
            })
        defer { try? terminal.terminate() }

        if written == 1 {
            try await terminal.sendInput([65])
        } else {
            await #expect(throws: TerminalHostError.self) { try await terminal.sendInput([65]) }
        }
        await #expect(throws: TerminalHostError.self) { try await terminal.sendInput([66]) }
    }

    @Test func inputTraceSeparatesQueueWaitFromActualPTYWrite() async throws {
        let trace = PresentationPerformanceTrace(isEnabled: true)
        let queue = DispatchQueue(label: "MuxHaven.test.input-trace")
        let state = try queue.sync {
            let (_, changes) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            return try HostedTerminal.State(spec: TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "exec sleep 30"],
                workingDirectory: "/tmp", title: "Input trace", harness: .shell),
                queue: queue, changes: changes, performanceTrace: trace)
        }
        defer { queue.sync { state.finish() } }

        let submittedAt = DispatchTime.now().uptimeNanoseconds - 50_000_000
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async {
                state.sendInput(Array("x".utf8), submittedAt: submittedAt, completion: continuation)
            }
        }

        let marks = trace.snapshot()
        let queueWait = try #require(marks.first { $0.phase == .inputQueueWait })
        #expect(queueWait.byteCount == 1)
        #expect(queueWait.durationNanoseconds >= 50_000_000)
        let writeWait = try #require(marks.first { $0.phase == .inputWriteWait })
        #expect(writeWait.byteCount == 1)
        let write = try #require(marks.first { $0.phase == .inputWrite })
        #expect(write.byteCount == 1)
    }
}
