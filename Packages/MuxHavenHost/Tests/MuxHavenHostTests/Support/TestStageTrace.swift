#if canImport(Darwin)
import Foundation

/// Test-only stage observations for diagnosing an intermittent mixed
/// full-suite failure. It prints monotonic elapsed milestones and is never
/// used as assertion evidence: missing observations stay absent, and a
/// failure here cannot replace the original thrown error or assertion.
struct TestStageTrace: Sendable {
    let name: String
    private let origin = ContinuousClock.now

    init(_ name: String) { self.name = name }

    func mark(_ stage: String, _ detail: String = "") {
        let elapsed = origin.duration(to: .now)
        print("stage-diagnostic: test=\(name) stage=\(stage) elapsed=\(elapsed)\(detail.isEmpty ? "" : " " + detail)")
    }

    func failure(_ stage: String, _ error: any Error, observations: [String] = []) {
        mark(stage, "result=failed error=\(String(reflecting: error))")
        for observation in observations {
            mark("observed", observation)
        }
    }
}
#endif
