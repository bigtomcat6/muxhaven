import Dispatch
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenHost

@Suite(.serialized)
struct HostedTerminalInputTraceTests {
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
