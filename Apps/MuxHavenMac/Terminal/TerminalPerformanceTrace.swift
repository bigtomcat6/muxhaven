#if os(macOS)
import Dispatch
import Foundation
#if canImport(os)
import os
#endif

/// Opt-in structural timing for one terminal attachment in the Mac client.
///
/// Recorded marks contain only an opaque sample identifier, monotonic time,
/// phase and byte/row counts. Input bytes, terminal text, titles and paths are
/// never accepted by this type. It is enabled only when
/// `MUXHAVEN_PERFORMANCE_TRACE=1` is present in the app process environment.
/// The UUID identifies this tracer, not an input or a cross-process sample.
///
/// The store is locked because input delivery and main-actor presentation can
/// record concurrently. Every
/// mutable field is guarded by that lock; `isEnabled` and `capacity` are
/// immutable after initialization.
final class TerminalPerformanceTrace: @unchecked Sendable {
    enum Phase: String, Sendable, Equatable {
        case inputSent
        case presentationApplied
    }

    struct Mark: Equatable, Sendable {
        let sampleID: UUID
        let phase: Phase
        let monotonicNanoseconds: UInt64
        let byteCount: Int
        let rowCount: Int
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
        isEnabled: Bool = TerminalPerformanceTrace.environmentEnabled,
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
#else
            signposter = nil
#endif
        } else {
#if canImport(os)
            signposter = nil
#endif
        }
    }

    /// Records that the client handed the accepted input to the Host. The byte
    /// count is kept; the bytes themselves never reach this boundary.
    func inputSent(byteCount: Int) {
        record(phase: .inputSent, byteCount: byteCount, rowCount: 0)
    }

    /// Records application to the display emulator, not renderer completion.
    func presentationApplied(byteCount: Int, rowCount: Int) {
        record(phase: .presentationApplied, byteCount: byteCount, rowCount: rowCount)
    }

    func snapshot() -> [Mark] {
        guard isEnabled else { return [] }
        lock.lock()
        defer { lock.unlock() }
        return marks
    }

    /// Returns without a lock, a timestamp or a sample UUID when tracing is off.
    private func record(phase: Phase, byteCount: Int, rowCount: Int) {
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
            rowCount: rowCount
        )
        if marks.count == capacity { marks.removeFirst(marks.count - capacity + 1) }
        marks.append(mark)
        lock.unlock()
        emit(mark)
    }

    private func emit(_ mark: Mark) {
#if canImport(os)
        guard let signposter else { return }
        let id = signposter.makeSignpostID()
        signposter.emitEvent(
            "terminalMark",
            id: id,
            "\(mark.phase.rawValue, privacy: .public) bytes=\(mark.byteCount, privacy: .public) rows=\(mark.rowCount, privacy: .public)"
        )
#endif
    }
}
#endif
