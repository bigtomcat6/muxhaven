import Dispatch
import Foundation
#if canImport(os)
import os
#endif

/// Opt-in structural timing for Host-side terminal presentation and input.
///
/// The tracer stores only an opaque sample identifier, monotonic time, phase,
/// byte/row counts and a duration. It never receives terminal bytes, key values,
/// titles, commands, directories or provider text. It is enabled only when
/// `MUXHAVEN_PERFORMANCE_TRACE=1` is present in the Host process environment.
/// The UUID identifies this tracer, not an input or a cross-process sample.
///
/// The lock protects the bounded store and lazy sample identifier because the
/// Host owns several serial queues and tests may read a snapshot concurrently.
final class PresentationPerformanceTrace: @unchecked Sendable {
    enum Phase: String, Sendable, Equatable {
        case encode
        case fullResync
        /// Time from a client input call to the terminal queue running it.
        case inputQueueWait
        /// Time on the terminal queue before the PTY writer accepted the bytes.
        case inputWriteWait
        /// Actual PTY writer completion, excluding earlier queue waits.
        case inputWrite
    }

    struct Mark: Equatable, Sendable {
        let sampleID: UUID
        let phase: Phase
        let monotonicNanoseconds: UInt64
        let byteCount: Int
        let rowCount: Int
        let durationNanoseconds: UInt64
    }

    static let environmentKey = "MUXHAVEN_PERFORMANCE_TRACE"
    static let environmentEnabled = ProcessInfo.processInfo.environment[environmentKey] == "1"

    let isEnabled: Bool
    private let capacity: Int
    private let now: @Sendable () -> UInt64
    private let makeSampleID: @Sendable () -> UUID
    private let lock = NSLock()
    private var sampleID: UUID?
    private var marks: [Mark] = []
#if canImport(os)
    private let signposter: OSSignposter?
#endif

    init(
        isEnabled: Bool = PresentationPerformanceTrace.environmentEnabled,
        capacity: Int = 4_096,
        now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        makeSampleID: @escaping @Sendable () -> UUID = { UUID() }
    ) {
        self.isEnabled = isEnabled
        self.capacity = max(1, capacity)
        self.now = now
        self.makeSampleID = makeSampleID
        if isEnabled {
            marks.reserveCapacity(self.capacity)
#if canImport(os)
            signposter = OSSignposter(subsystem: "org.muxhaven.local", category: "TerminalPerformance")
#endif
        } else {
#if canImport(os)
            signposter = nil
#endif
        }
    }

    /// Returns without a lock, a timestamp or a sample UUID when tracing is off.
    func record(phase: Phase, byteCount: Int, rowCount: Int,
                durationNanoseconds: UInt64 = 0) {
        guard isEnabled else { return }
        let timestamp = now()
        lock.lock()
        let sampleID = sampleID ?? makeSampleID()
        if self.sampleID == nil { self.sampleID = sampleID }
        let mark = Mark(
            sampleID: sampleID,
            phase: phase,
            monotonicNanoseconds: timestamp,
            byteCount: byteCount,
            rowCount: rowCount,
            durationNanoseconds: durationNanoseconds
        )
        if marks.count == capacity { marks.removeFirst(marks.count - capacity + 1) }
        marks.append(mark)
        lock.unlock()
        emit(mark)
    }

    func snapshot() -> [Mark] {
        guard isEnabled else { return [] }
        lock.lock()
        defer { lock.unlock() }
        return marks
    }

    private func emit(_ mark: Mark) {
#if canImport(os)
        guard let signposter else { return }
        let id = signposter.makeSignpostID()
        signposter.emitEvent(
            "terminalMark",
            id: id,
            "\(mark.phase.rawValue, privacy: .public) bytes=\(mark.byteCount, privacy: .public) rows=\(mark.rowCount, privacy: .public) duration_us=\(mark.durationNanoseconds / 1_000, privacy: .public)"
        )
#endif
    }
}
