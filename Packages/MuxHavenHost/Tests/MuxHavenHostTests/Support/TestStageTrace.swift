#if canImport(Darwin)
import Foundation
import Darwin

/// Test-only stage observations for diagnosing an intermittent mixed
/// full-suite failure. It writes each milestone directly to stderr and is
/// never used as assertion evidence: missing observations stay absent, and a
/// failure here cannot replace the original thrown error or assertion.
///
/// The direct `write(2)` matters: Foundation block-buffers stdout when it is a
/// pipe, so a test that blocks can lose the markers that name its last stage.
/// The helper PID lets a CI process tree be matched to the lines it emitted.
final class TestStageTrace: @unchecked Sendable {
    let name: String
    private let origin = ContinuousClock.now
    private let lock = NSLock()
    private var last = "none"

    init(_ name: String) { self.name = name }

    func mark(_ stage: String, _ detail: String = "") {
        let elapsed = origin.duration(to: .now)
        let line = "stage-diagnostic: test=\(name) stage=\(stage) elapsed=\(elapsed) helper=\(getpid())\(detail.isEmpty ? "" : " " + detail)"
        lock.withLock {
            last = stage
            Self.writeLine(line)
        }
    }

    func failure(_ stage: String, _ error: any Error, observations: [String] = []) {
        mark(stage, "result=failed error=\(String(reflecting: error))")
        for observation in observations {
            mark("observed", observation)
        }
    }

    var lastStage: String { lock.withLock { last } }

    private static func writeLine(_ line: String) {
        let bytes = Array((line + "\n").utf8)
        bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var written = 0
            while written < buffer.count {
                let result = Darwin.write(STDERR_FILENO, base.advanced(by: written), buffer.count - written)
                if result > 0 {
                    written += result
                } else if result < 0, errno == EINTR {
                    continue
                } else {
                    return
                }
            }
        }
    }
}
#endif
