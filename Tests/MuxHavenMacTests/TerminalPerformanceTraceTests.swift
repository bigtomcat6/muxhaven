#if os(macOS)
import Dispatch
import Foundation
import Testing
import AppKit
import SwiftUI
import SwiftTerm
import MuxHavenCore
@testable import MuxHavenMac

private final class TerminalTraceFixtureCounters: @unchecked Sendable {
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

@Suite("Terminal performance trace")
struct TerminalPerformanceTraceTests {
    @Test func disabledTraceStoresNoRecordsAndDoesNotCreateSamples() {
        let counters = TerminalTraceFixtureCounters()
        let trace = TerminalPerformanceTrace(
            isEnabled: false,
            now: { counters.nextTick() },
            makeSampleID: { counters.makeSampleID() }
        )

        for _ in 0..<1_000 {
            trace.inputSent(byteCount: 1)
            trace.presentationApplied(byteCount: 4_096, rowCount: 24)
        }

        #expect(trace.snapshot().isEmpty)
        #expect(counters.sampleIDCount == 0)
    }

    @Test func recordsOnlyInputAndApplicationPhasesAtTheClientBoundary() {
        let counters = TerminalTraceFixtureCounters()
        let trace = TerminalPerformanceTrace(
            isEnabled: true,
            now: { counters.nextTick() },
            makeSampleID: { counters.makeSampleID() }
        )

        trace.inputSent(byteCount: 12)
        trace.presentationApplied(byteCount: 640, rowCount: 24)

        let marks = trace.snapshot()
        #expect(marks.map(\.phase) == [.inputSent, .presentationApplied])
        #expect(marks[0].byteCount == 12)
        #expect(marks[0].rowCount == 0)
        #expect(marks[1].byteCount == 640)
        #expect(marks[1].rowCount == 24)
        #expect(marks.allSatisfy { $0.sampleID == marks[0].sampleID })
        #expect(marks[1].monotonicNanoseconds > marks[0].monotonicNanoseconds)
    }

    @Test func inputRecordsOnlyDelivery() {
        let trace = TerminalPerformanceTrace(isEnabled: true)
        trace.inputSent(byteCount: 3)
        #expect(trace.snapshot().map(\.phase) == [.inputSent])
    }

    @Test func recordsNeverContainTerminalContent() {
        let trace = TerminalPerformanceTrace(isEnabled: true)
        let secret = "private-provider-command --token=never-record-this"
        // The trace boundary accepts sizes, never the bytes or text itself.
        trace.inputSent(byteCount: secret.utf8.count)
        trace.presentationApplied(byteCount: secret.utf8.count, rowCount: 24)

        let marks = trace.snapshot()
        let description = String(describing: marks)
        #expect(!description.contains(secret))
        #expect(!description.contains("never-record-this"))
        let mirror = Mirror(reflecting: marks[0])
        #expect(mirror.children.allSatisfy { !($0.value is String) })
    }

    @Test func enabledTraceKeepsOnlyItsBoundedCapacity() {
        let counters = TerminalTraceFixtureCounters()
        let trace = TerminalPerformanceTrace(
            isEnabled: true,
            capacity: 2,
            now: { counters.nextTick() },
            makeSampleID: { counters.makeSampleID() }
        )

        for index in 0..<5 {
            trace.inputSent(byteCount: index)
        }

        let marks = trace.snapshot()
        #expect(marks.count == 2)
        #expect(marks.map(\.byteCount) == [3, 4])
        #expect(counters.sampleIDCount == 1)
    }
}

@MainActor @Suite(.serialized)
struct TerminalPerformanceAttachmentTests {
    @Test func attachmentNeverClaimsTheUnattributedProcessWideRendererHook() async throws {
        _ = NSApplication.shared
        let host = DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/synthetic"))
        let session = try #require(await host.sessions().first)
        let profile = TerminalProfile(font: .monospacedSystemFont(ofSize: 11, weight: .regular),
            foreground: .white, background: .black, backgroundOpacity: 1, cursor: nil,
            selection: nil, ansi: Array(repeating: .black, count: 16))
        let previous = TerminalView.onFramePresented
        defer { TerminalView.onFramePresented = previous }
        TerminalView.onFramePresented = nil
        let page = NSHostingView(rootView: AnyView(TerminalAttachmentView(host: host, terminalID: session.id, profile: profile)))
        page.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        page.layoutSubtreeIfNeeded()
        #expect(TerminalView.onFramePresented == nil)
        // A frame from any other terminal must not be consumed by this attachment.
        let counters = TerminalTraceFixtureCounters()
        TerminalView.onFramePresented = { _ = counters.makeSampleID() }
        page.rootView = AnyView(EmptyView())
        page.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(20))
        TerminalView.onFramePresented?()
        #expect(counters.sampleIDCount >= 1)
    }
}
#endif
