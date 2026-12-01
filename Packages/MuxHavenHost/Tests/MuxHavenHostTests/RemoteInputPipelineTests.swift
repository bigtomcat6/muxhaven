import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

struct RemoteInputPipelineTests {
    private func grant() throws -> ControlGrant {
        .init(deviceID: try DeviceID(spkiSHA256: Data(repeating: 1, count: 32)), connectionID: UUID(), generation: UUID(), session: .init(hostID: UUID(), terminalID: TerminalSessionID()), attachmentID: UUID(), epoch: UUID(), nextInputSequence: 1)
    }
    @Test func pasteAndResizeStayOrdered() throws {
        let pipeline = RemoteInputPipeline()
        let grant = try grant()
        let grid = try TerminalGrid(columns: 91, rows: 31)
        try pipeline.enqueue(.focus(true), grant: grant)
        try pipeline.enqueue(.input(Data("paste".utf8)), grant: grant)
        try pipeline.enqueue(.resize(try TerminalGrid(columns: 90, rows: 30)), grant: grant)
        try pipeline.enqueue(.resize(grid), grant: grant)
        let events = try (0..<3).map { _ in try #require(try pipeline.next()) }
        #expect(events.map(\.event) == [.focus(true), .input(Data("paste".utf8)), .resize(grid)])
        #expect(events.map(\.inputSequence) == [1, 2, 3])
        #expect(pipeline.outstandingEvents == 3)
        try pipeline.acknowledge(sequence: 2)
        #expect(pipeline.outstandingEvents == 1)
        try pipeline.acknowledge(sequence: 3)
        #expect(pipeline.outstandingEvents == 0)
    }
    @Test func ingressIsBoundedBeforeAsyncDelivery() throws {
        let pipeline = RemoteInputPipeline()
        let grant = try grant()
        try pipeline.enqueue(.input(Data(repeating: 65, count: 65_536)), grant: grant)
        #expect(pipeline.outstandingBytes == 65_536)
        _ = try pipeline.next()
        #expect(pipeline.outstandingBytes == 65_536)
        #expect(throws: RemoteInputPipeline.Failure.overflow) { try pipeline.enqueue(.input(Data([66])), grant: grant) }
        #expect(pipeline.outstandingBytes == 0)
        #expect(throws: RemoteInputPipeline.Failure.invalidated) { try pipeline.next() }
    }
    @Test func eventCapAndUnknownAcknowledgementFailClosed() throws {
        let p = RemoteInputPipeline(); let g = try grant()
        for _ in 0..<256 { try p.enqueue(.focus(true), grant: g) }
        #expect(throws: RemoteInputPipeline.Failure.overflow) { try p.enqueue(.focus(false), grant: g) }
        let q = RemoteInputPipeline()
        try q.enqueue(.input(Data([65])), grant: g)
        #expect(throws: RemoteInputPipeline.Failure.unknownResult) { try q.acknowledge(sequence: 1) }
        #expect(throws: RemoteInputPipeline.Failure.invalidated) { try q.next() }
    }
    @Test func invalidationNeverResolvesOldEventsAgainstNewGrant() throws {
        let p = RemoteInputPipeline(); let g = try grant()
        try p.enqueue(.input(Data([65])), grant: g)
        p.invalidate()
        #expect(throws: RemoteInputPipeline.Failure.invalidated) { try p.enqueue(.input(Data([66])), grant: try grant()) }
        #expect(p.outstandingEvents == 0)
    }
}
