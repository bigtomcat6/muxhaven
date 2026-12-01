import Foundation
import MuxHavenHost
import Testing

@Suite("Generic SSE decoding")
struct SSEDecoderTests {
    @Test func decodesEventSplitAcrossChunks() {
        var decoder = SSEDecoder()
        #expect(decoder.feed(Data("event: a\nda".utf8)).isEmpty)
        #expect(decoder.feed(Data("ta: x\n\n".utf8)) == [SSEEvent(event: "a", data: "x", id: nil)])
    }

    @Test func joinsMultilineData() {
        var decoder = SSEDecoder()
        #expect(decoder.feed(Data("data: a\ndata: b\n\n".utf8)) == [SSEEvent(event: nil, data: "a\nb", id: nil)])
    }

    @Test func ignoresComments() {
        var decoder = SSEDecoder()
        #expect(decoder.feed(Data(": ping\n\n".utf8)).isEmpty)
        #expect(decoder.feed(Data("data: a\n: ping\ndata: b\n\n".utf8)) == [SSEEvent(event: nil, data: "a\nb", id: nil)])
    }

    @Test func acceptsCRLF() {
        var decoder = SSEDecoder()
        #expect(decoder.feed(Data("data: x\r\n\r\n".utf8)) == [SSEEvent(event: nil, data: "x", id: nil)])
    }

    @Test func acceptsBareCR() {
        var decoder = SSEDecoder()
        #expect(decoder.feed(Data("data: x\r\rdata: y\r\r".utf8)) == [
            SSEEvent(event: nil, data: "x", id: nil), SSEEvent(event: nil, data: "y", id: nil)
        ])
    }

    @Test func splitCRLFDoesNotDispatchExtraEvents() {
        var decoder = SSEDecoder()
        #expect(decoder.feed(Data("data: x\r".utf8)).isEmpty)
        #expect(decoder.feed(Data("\n\r".utf8)) == [SSEEvent(event: nil, data: "x", id: nil)])
        #expect(decoder.feed(Data("\ndata: y\r\n\r".utf8)) == [SSEEvent(event: nil, data: "y", id: nil)])
        #expect(decoder.feed(Data("\n".utf8)).isEmpty)
    }

    @Test func everyUTF8AndFramingBoundaryPreservesEvent() {
        let bytes = Array("event: 更新\r\nid: synthetic\r\ndata: 你好🙂\r\ndata: e\u{301}\r\n\r\n".utf8)
        let expected = [SSEEvent(event: "更新", data: "你好🙂\ne\u{301}", id: "synthetic")]
        for split in 0...bytes.count {
            var decoder = SSEDecoder()
            let first = decoder.feed(Data(bytes[..<split]))
            #expect(first + decoder.feed(Data(bytes[split...])) == expected, "Split at byte \(split)")
        }
        var decoder = SSEDecoder()
        var events: [SSEEvent] = []
        for byte in bytes { events += decoder.feed(Data([byte])) }
        #expect(events == expected)
    }

    @Test func replacesInvalidUTF8WithoutLosingFraming() {
        var decoder = SSEDecoder()
        let bytes = Data("data: ".utf8) + Data([0xc3, 0x28, 0xff]) + Data("\n\ndata: ok\n\n".utf8)
        #expect(decoder.feed(bytes) == [
            SSEEvent(event: nil, data: "\u{fffd}(\u{fffd}", id: nil), SSEEvent(event: nil, data: "ok", id: nil)
        ])
    }

    @Test func ignoresOnlyInitialUTF8BOMAcrossChunks() {
        var decoder = SSEDecoder()
        #expect(decoder.feed(Data([0xef])).isEmpty)
        #expect(decoder.feed(Data([0xbb])).isEmpty)
        #expect(decoder.feed(Data([0xbf]) + Data("data: x\n\ndata: \u{feff}y\n\n".utf8)) == [
            SSEEvent(event: nil, data: "x", id: nil), SSEEvent(event: nil, data: "\u{feff}y", id: nil)
        ])
    }

    @Test func ignoresUnknownAndInvalidFields() {
        var decoder = SSEDecoder()
        #expect(decoder.feed(Data("unknown: ignored\nData: wrong case\nretry: not-a-number\nretry: 100\nno-colon\n\n".utf8)).isEmpty)
        #expect(decoder.feed(Data("event: a\nevent: b\nid: old\nid: invalid\0id\ndata: x\n\n".utf8)) == [
            SSEEvent(event: "b", data: "x", id: "old")
        ])
    }

    @Test func splitsAtFirstColonAndRemovesOnlyOneSpace() {
        var decoder = SSEDecoder()
        #expect(decoder.feed(Data("event:a:b\nid:  value\ndata:  x:y\ndata:\tz\n\n".utf8)) == [
            SSEEvent(event: "a:b", data: " x:y\n\tz", id: " value")
        ])
    }

    @Test func emptyDataDispatchesButMetadataAloneDoesNot() {
        var decoder = SSEDecoder()
        #expect(decoder.feed(Data("event: unused\nid: synthetic\n\n".utf8)).isEmpty)
        #expect(decoder.feed(Data("data\n\ndata:\n\n".utf8)) == [
            SSEEvent(event: nil, data: "", id: "synthetic"), SSEEvent(event: nil, data: "", id: "synthetic")
        ])
    }

    @Test func eventTypeResetsAndLastIDPersistsUntilCleared() {
        var decoder = SSEDecoder()
        #expect(decoder.feed(Data("event: a\nid: synthetic\ndata: one\n\ndata: two\n\nevent:\nid:\ndata: three\n\n".utf8)) == [
            SSEEvent(event: "a", data: "one", id: "synthetic"),
            SSEEvent(event: nil, data: "two", id: "synthetic"),
            SSEEvent(event: nil, data: "three", id: "")
        ])
    }

    @Test func unfinishedEventIsNotDispatchedByEmptyFeed() {
        var decoder = SSEDecoder()
        #expect(decoder.feed(Data("data: pending\n".utf8)).isEmpty)
        #expect(decoder.feed(Data()).isEmpty)
        #expect(decoder.feed(Data("\n".utf8)) == [SSEEvent(event: nil, data: "pending", id: nil)])
        #expect(decoder.feed(Data("data: partial".utf8)).isEmpty)
        #expect(decoder.feed(Data()).isEmpty)
        #expect(decoder.feed(Data("\n\n".utf8)) == [SSEEvent(event: nil, data: "partial", id: nil)])
    }

    @Test func dropsOversizedEventAndRecovers() {
        var decoder = SSEDecoder()
        let bytes = Data("data: ".utf8) + Data(repeating: 0x78, count: 2 * 1_024 * 1_024) + Data("\n\ndata: ok\n\n".utf8)
        #expect(decoder.feed(bytes) == [SSEEvent(event: nil, data: "ok", id: nil)])
    }

    @Test func exactLimitAcceptsAndOneByteOverDrops() {
        var decoder = SSEDecoder(maximumEventBytes: 16)
        #expect(decoder.feed(Data("data: 123456789\n\n".utf8)) == [SSEEvent(event: nil, data: "123456789", id: nil)])
        #expect(decoder.feed(Data("data: 1234567890\n\ndata: ok\n\n".utf8)) == [SSEEvent(event: nil, data: "ok", id: nil)])
    }

    @Test func limitCountsUTF8BytesNotCharactersAndBothCRLFBytes() {
        var decoder = SSEDecoder(maximumEventBytes: 10)
        #expect(decoder.feed(Data("data: 界\n\n".utf8)) == [SSEEvent(event: nil, data: "界", id: nil)])
        #expect(decoder.feed(Data("data: 界\r".utf8)).isEmpty)
        #expect(decoder.feed(Data("\n\r\ndata: ok\r\n\r\n".utf8)) == [SSEEvent(event: nil, data: "ok", id: nil)])
    }

    @Test func oversizedEventDropsAllDataAndPendingMetadataUntilBlankLine() {
        var decoder = SSEDecoder(maximumEventBytes: 48)
        #expect(decoder.feed(Data("id: retained\ndata: old\n\n".utf8)) == [SSEEvent(event: nil, data: "old", id: "retained")])
        #expect(decoder.feed(Data("event: bad\nid: discarded\ndata: partial\n".utf8)).isEmpty)
        #expect(decoder.feed(Data(repeating: 0x78, count: 100)).isEmpty)
        #expect(decoder.feed(Data("\ndata: not-a-new-event\n".utf8)).isEmpty)
        #expect(decoder.feed(Data("\ndata: ok\n\n".utf8)) == [SSEEvent(event: nil, data: "ok", id: "retained")])
    }

    @Test func boundsAccumulatedMultilineDataAcrossManyChunks() {
        var decoder = SSEDecoder(maximumEventBytes: 64)
        for _ in 0..<1_000 { #expect(decoder.feed(Data("data: x\n".utf8)).isEmpty) }
        #expect(decoder.feed(Data("\ndata: ok\n\n".utf8)) == [SSEEvent(event: nil, data: "ok", id: nil)])
    }

    @Test func boundsRepeatedMetadataCommentsAndUnknownFields() {
        for field in ["event: x\n", "id: x\n", ": ping\n", "unknown: x\n"] {
            var decoder = SSEDecoder(maximumEventBytes: 64)
            for _ in 0..<1_000 { #expect(decoder.feed(Data(field.utf8)).isEmpty) }
            #expect(decoder.feed(Data("data: dropped\n\ndata: ok\n\n".utf8)) == [SSEEvent(event: nil, data: "ok", id: nil)])
        }
    }

    @Test func boundsUnterminatedLineAndRecoversAfterMixedNewlines() {
        var decoder = SSEDecoder(maximumEventBytes: 32)
        for _ in 0..<1_000 { #expect(decoder.feed(Data(repeating: 0x78, count: 1_024)).isEmpty) }
        #expect(decoder.feed(Data("\r\n\rdata: ok\n\n".utf8)) == [SSEEvent(event: nil, data: "ok", id: nil)])
    }

    @Test func nonpositiveLimitsDropWithoutTrapping() {
        for limit in [0, -1, Int.min] {
            var decoder = SSEDecoder(maximumEventBytes: limit)
            #expect(decoder.feed(Data("data: x\n\ndata\n\n".utf8)).isEmpty)
        }
    }
}
