import Dispatch
import Foundation
import Testing
@testable import MuxHavenHost

private final class TraceFixtureCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var samples = 0
    private var tick: UInt64 = 0

    func makeSampleID() -> UUID {
        lock.lock()
        defer { lock.unlock() }
        samples += 1
        return UUID()
    }

    var sampleIDCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return samples
    }

    func nextTick() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        tick += 1
        return tick
    }
}

@Suite("Presentation performance trace")
struct PerformanceTraceTests {
    private func screen(columns: Int = 80, rows: Int = 24) throws -> CanonicalScreen {
        try CanonicalScreen(columns: columns, rows: rows)
    }

    @Test func disabledTraceStoresNoRecordsAndDoesNotCreateSamples() {
        let counters = TraceFixtureCounters()
        let trace = PresentationPerformanceTrace(
            isEnabled: false,
            now: { counters.nextTick() },
            makeSampleID: { counters.makeSampleID() }
        )

        for _ in 0..<1_000 {
            trace.record(phase: .encode, byteCount: 4_096, rowCount: 24)
        }

        #expect(trace.snapshot().isEmpty)
        #expect(counters.sampleIDCount == 0)
    }

    @Test func disabledTraceLeavesProductionEncodingUnrecorded() throws {
        let counters = TraceFixtureCounters()
        let trace = PresentationPerformanceTrace(
            isEnabled: false,
            now: { counters.nextTick() },
            makeSampleID: { counters.makeSampleID() }
        )
        let screen = try screen()
        screen.feed(Array("synthetic line\r\n".utf8))
        var encoder = PresentationEncoder()

        _ = encoder.fullResync(from: screen, trace: trace)
        screen.feed(Array("next line\r\n".utf8))
        _ = encoder.update(from: screen, trace: trace)

        #expect(trace.snapshot().isEmpty)
        #expect(counters.sampleIDCount == 0)
    }

    @Test func productionEncoderRecordsFullResyncAndIncrementalEncode() throws {
        let counters = TraceFixtureCounters()
        let trace = PresentationPerformanceTrace(
            isEnabled: true,
            now: { counters.nextTick() },
            makeSampleID: { counters.makeSampleID() }
        )
        let screen = try screen()
        screen.feed(Array("first synthetic line\r\n".utf8))
        var encoder = PresentationEncoder()

        let full = encoder.fullResync(from: screen, trace: trace)
        screen.feed(Array("second synthetic line\r\n".utf8))
        let update = encoder.update(from: screen, trace: trace)

        let marks = trace.snapshot()
        #expect(marks.map(\.phase) == [.fullResync, .encode])
        #expect(marks[0].byteCount == full.count)
        #expect(marks[1].byteCount == update.count)
        #expect(marks.allSatisfy { $0.rowCount == 24 })
        #expect(marks.dropFirst().allSatisfy { $0.monotonicNanoseconds > marks[0].monotonicNanoseconds })
        #expect(marks.allSatisfy { $0.sampleID == marks[0].sampleID })
    }

    @Test func recordsNeverContainTerminalContent() throws {
        let trace = PresentationPerformanceTrace(isEnabled: true)
        let secret = "private-provider-command --token=never-record-this"
        let screen = try screen()
        screen.feed(Array("\(secret)\r\n".utf8))
        var encoder = PresentationEncoder()

        _ = encoder.fullResync(from: screen, trace: trace)

        let marks = trace.snapshot()
        #expect(marks.count == 1)
        let description = String(describing: marks)
        #expect(!description.contains(secret))
        #expect(!description.contains("never-record-this"))
        let mirror = Mirror(reflecting: try #require(marks.first))
        #expect(mirror.children.allSatisfy { !($0.value is String) })
    }

    @Test func inputSubstageDurationsAreRecordedWithoutContent() throws {
        let trace = PresentationPerformanceTrace(isEnabled: true)
        trace.record(phase: .inputQueueWait, byteCount: 1, rowCount: 0, durationNanoseconds: 7)
        trace.record(phase: .inputWriteWait, byteCount: 1, rowCount: 0, durationNanoseconds: 8)
        trace.record(phase: .inputWrite, byteCount: 1, rowCount: 0, durationNanoseconds: 9)

        let marks = trace.snapshot()
        #expect(marks.map(\.phase) == [.inputQueueWait, .inputWriteWait, .inputWrite])
        #expect(marks.map(\.durationNanoseconds) == [7, 8, 9])
        #expect(marks.allSatisfy { $0.byteCount == 1 && $0.rowCount == 0 })
        let mirror = Mirror(reflecting: try #require(marks.first))
        #expect(mirror.children.allSatisfy { !($0.value is String) })
    }

    @Test func enabledTraceKeepsOnlyItsBoundedCapacity() {
        let counters = TraceFixtureCounters()
        let trace = PresentationPerformanceTrace(
            isEnabled: true,
            capacity: 3,
            now: { counters.nextTick() },
            makeSampleID: { counters.makeSampleID() }
        )

        for index in 0..<7 {
            trace.record(phase: .encode, byteCount: index, rowCount: 24)
        }

        let marks = trace.snapshot()
        #expect(marks.count == 3)
        #expect(marks.map(\.byteCount) == [4, 5, 6])
        #expect(marks.allSatisfy { $0.sampleID == marks[0].sampleID })
        #expect(counters.sampleIDCount == 1)
    }
}
