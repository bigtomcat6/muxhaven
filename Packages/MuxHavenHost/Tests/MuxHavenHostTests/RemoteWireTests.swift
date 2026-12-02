import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

struct RemoteWireTests {
    private let connectionID = UUID()
    private let generation = UUID()
    private let reference = RemoteSessionReference(hostID: UUID(), terminalID: TerminalSessionID())

    private func message(_ payload: RemoteMessage.Payload, sequence: UInt64 = 1) throws -> RemoteMessage {
        try RemoteMessage(requestID: UUID(), connectionID: connectionID, generation: generation,
                          sequence: sequence, payload: payload)
    }
    private func snapshot(_ attachment: UUID, id: UUID, index: Int, total: Int, count: Int, last: Bool) throws -> RemoteMessage {
        try message(.snapshot(RemoteSnapshotChunk(session: reference, attachmentID: attachment, snapshotID: id,
            grid: TerminalGrid(columns: 80, rows: 24), chunkIndex: index, totalBytes: total,
            bytes: Data(repeating: 65, count: count), isLast: last)), sequence: UInt64(index + 1))
    }
    private func framed(_ body: Data) -> Data {
        let n = UInt32(body.count)
        return Data([UInt8(n >> 24), UInt8((n >> 16) & 255), UInt8((n >> 8) & 255), UInt8(n & 255)]) + body
    }
    private func appendInReadChunks(_ bytes: Data, to decoder: inout RemoteWireDecoder) throws -> [RemoteMessage] {
        var result: [RemoteMessage] = []
        for start in stride(from: 0, to: bytes.count, by: 65_536) {
            result += try decoder.append(bytes.subdata(in: start..<min(bytes.count, start + 65_536)))
        }
        return result
    }

    @Test func rejectsOversizeBeforeAllocation() throws {
        for length: UInt32 in [0, 1_048_573, 1_048_577, UInt32.max] {
            var decoder = RemoteWireDecoder()
            let header = Data([UInt8(length >> 24), UInt8((length >> 16) & 255), UInt8((length >> 8) & 255), UInt8(length & 255)])
            #expect(throws: RemoteWireError.invalidLength(Int(length))) { try decoder.append(header) }
            #expect(decoder.bufferedByteCount == 0)
            #expect(throws: RemoteWireError.closed) { try decoder.append(Data()) }
        }
        var decoder = RemoteWireDecoder()
        #expect(throws: RemoteWireError.readTooLarge) { try decoder.append(Data(repeating: 0, count: 65_537)) }
    }

    @Test func decodesFragmentedAndCoalescedFrames() throws {
        let ping = try message(.heartbeat(.ping(UUID())))
        let pong = try message(.heartbeat(.pong(UUID())), sequence: 2)
        let first = try RemoteWireCodec.encode(ping)
        let both = first + (try RemoteWireCodec.encode(pong))
        for split in 0...first.count {
            var decoder = RemoteWireDecoder()
            let a = try decoder.append(both.prefix(split))
            let b = try decoder.append(both.dropFirst(split))
            #expect(a + b == [ping, pong])
            try decoder.finish()
            #expect(decoder.bufferedByteCount == 0)
        }
        var oneByteDecoder = RemoteWireDecoder()
        var output: [RemoteMessage] = []
        for byte in both { output += try oneByteDecoder.append(Data([byte])) }
        #expect(output == [ping, pong])
        try oneByteDecoder.finish()
    }

    @Test func rejectsTruncatedEOFAndMalformedFields() throws {
        let valid = try RemoteWireCodec.encode(message(.heartbeat(.ping(UUID()))))
        for size in 1..<valid.count {
            var decoder = RemoteWireDecoder()
            _ = try decoder.append(valid.prefix(size))
            #expect(throws: RemoteWireError.truncatedFrame) { try decoder.finish() }
            #expect(decoder.bufferedByteCount == 0)
        }
        for body in ["{}", "{", "[]", "{\"version\":1,\"tag\":\"heartbeat\",\"payload\":null}"] {
            var decoder = RemoteWireDecoder()
            #expect(throws: (any Error).self) { try decoder.append(framed(Data(body.utf8))) }
        }
    }

    @Test func rejectsUnknownPrivilegedTags() throws {
        let valid = try message(.heartbeat(.ping(UUID()))).encodedFrame()
        for tag in ["terminate", "create", "forget", "resize", "pair", "approve", "hostRequest"] {
            let body = Data(String(decoding: valid, as: UTF8.self).replacingOccurrences(of: "\"tag\":\"heartbeat\"", with: "\"tag\":\"\(tag)\"").utf8)
            var decoder = RemoteWireDecoder()
            #expect(throws: (any Error).self) { try decoder.append(framed(body)) }
        }
    }

    @Test func boundsDepthBeforeJSONDecodeAndHonorsEscapes() throws {
        let valid = try message(.history(.request(cursor: "quote \\\" [ { } ] \\\\ end", limit: 1)))
        var decoder = RemoteWireDecoder()
        #expect(try decoder.append(RemoteWireCodec.encode(valid)) == [valid])
        let base = String(decoding: try valid.encodedFrame(), as: UTF8.self)
        // Unknown fields still need preflight depth bounds before Foundation traverses them.
        let nested = String(repeating: "[", count: 16) + "0" + String(repeating: "]", count: 16)
        let excessive = String(base.dropLast()) + ",\"ignored\":" + nested + "}"
        var tooDeep = RemoteWireDecoder()
        #expect(throws: RemoteWireError.excessiveDepth) { try tooDeep.append(framed(Data(excessive.utf8))) }
        let allowed = String(base.dropLast()) + ",\"ignored\":" + String(repeating: "[", count: 15) + "0" + String(repeating: "]", count: 15) + "}"
        var atLimit = RemoteWireDecoder()
        #expect(try atLimit.append(framed(Data(allowed.utf8))) == [valid])
    }

    @Test func countsPrefixAndBase64AtExactFrameBoundary() throws {
        let base = try message(.preview(.lines(session: reference, lines: [""])))
        let overhead = try RemoteWireCodec.encode(base).count
        let exact = try message(.preview(.lines(session: reference, lines: [String(repeating: "A", count: 1_048_576 - overhead)])))
        let encoded = try RemoteWireCodec.encode(exact)
        #expect(encoded.count == 1_048_576)
        var decoder = RemoteWireDecoder()
        #expect(try appendInReadChunks(encoded, to: &decoder) == [exact])
        let over = try message(.preview(.lines(session: reference, lines: [String(repeating: "A", count: 1_048_577 - overhead)])))
        #expect(throws: (any Error).self) { try RemoteWireCodec.encode(over) }
        let chunk = try snapshot(UUID(), id: UUID(), index: 0, total: 262_144, count: 262_144, last: true)
        let chunkFrame = try RemoteWireCodec.encode(chunk)
        #expect(chunkFrame.count > 349_525 && chunkFrame.count < 1_048_576)
        var chunkDecoder = RemoteWireDecoder()
        #expect(try appendInReadChunks(chunkFrame, to: &chunkDecoder) == [chunk])
    }

    @Test func rejectsImpossibleSnapshotSequences() throws {
        let attachment = UUID(), id = UUID()
        let first = try snapshot(attachment, id: id, index: 0, total: 4, count: 2, last: false)
        let wrong = try snapshot(attachment, id: id, index: 2, total: 4, count: 2, last: true)
        var decoder = RemoteWireDecoder()
        _ = try decoder.append(RemoteWireCodec.encode(first))
        #expect(throws: RemoteWireError.invalidSnapshot) { try decoder.append(RemoteWireCodec.encode(wrong)) }
        var incomplete = RemoteWireDecoder()
        _ = try incomplete.append(RemoteWireCodec.encode(first))
        #expect(throws: RemoteWireError.truncatedSnapshot) { try incomplete.finish() }
        var interleaved = RemoteWireDecoder()
        _ = try interleaved.append(RemoteWireCodec.encode(first))
        #expect(throws: RemoteWireError.invalidSnapshot) {
            try interleaved.append(RemoteWireCodec.encode(snapshot(UUID(), id: UUID(), index: 0, total: 4, count: 2, last: false)))
        }
    }

    @Test func boundsSlowReaderQueue() throws {
        var scheduler = RemoteOutputScheduler()
        let attachment = UUID()
        try scheduler.registerAttachment(attachment)
        let delta = try message(.delta(RemotePresentationDelta(session: reference, attachmentID: attachment, bytes: Data(repeating: 65, count: 250_000))))
        let size = try RemoteWireCodec.encode(delta).count + 19
        try scheduler.enqueue(delta, attachmentID: attachment)
        #expect(try scheduler.nextFrame()?.count == size - 19)
        #expect(try scheduler.nextFrame() == nil)
        #expect(scheduler.presentationBytes(for: attachment) == size)
        try scheduler.enqueue(delta, attachmentID: attachment)
        try scheduler.enqueue(delta, attachmentID: attachment)
        #expect(scheduler.presentationBytes(for: attachment) == size * 3)
        #expect(throws: RemoteOutputError.attachmentOverflow(attachment)) { try scheduler.enqueue(delta, attachmentID: attachment) }
        #expect(scheduler.presentationBytes(for: attachment) == size) // active writer still owns bytes
        #expect(!scheduler.registeredAttachments.contains(attachment))
        #expect(throws: RemoteOutputError.attachmentNotRegistered(attachment)) { try scheduler.enqueue(delta, attachmentID: attachment) }
        scheduler.completeWrite()
        #expect(scheduler.presentationBytes(for: attachment) == 0)
        #expect(try scheduler.nextFrame() == nil)
    }

    @Test func controlProgressesBetweenSnapshotChunksAndPreservesAttachmentOrder() throws {
        var scheduler = RemoteOutputScheduler()
        let attachment = UUID(), id = UUID()
        try scheduler.registerAttachment(attachment)
        let first = try snapshot(attachment, id: id, index: 0, total: 4, count: 2, last: false)
        let last = try snapshot(attachment, id: id, index: 1, total: 4, count: 2, last: true)
        let control = try message(.heartbeat(.ping(UUID())))
        let delta = try message(.delta(RemotePresentationDelta(session: reference, attachmentID: attachment, bytes: Data([67]))))
        try scheduler.enqueue(first, attachmentID: attachment)
        try scheduler.enqueue(last, attachmentID: attachment)
        #expect(try scheduler.nextFrame().map { try RemoteMessage.decodeFrame($0.dropFirst(4)).payload } == first.payload)
        try scheduler.enqueue(control, attachmentID: nil)
        try scheduler.enqueue(delta, attachmentID: attachment)
        scheduler.completeWrite()
        #expect(try scheduler.nextFrame().map { try RemoteMessage.decodeFrame($0.dropFirst(4)).payload } == control.payload)
        scheduler.completeWrite()
        #expect(try scheduler.nextFrame().map { try RemoteMessage.decodeFrame($0.dropFirst(4)).payload } == last.payload)
        scheduler.completeWrite()
        #expect(try scheduler.nextFrame().map { try RemoteMessage.decodeFrame($0.dropFirst(4)).payload } == delta.payload)
    }

    @Test func controlBudgetIncludesActiveWriteAndCancellationReleasesOwnership() throws {
        var scheduler = RemoteOutputScheduler()
        let control = try message(.hello(RemoteHello(minimumVersion: 1, maximumVersion: 1, hostID: UUID(),
            build: RuntimeBuildIdentity(version: String(repeating: "a", count: 32_600), build: "fixture"), capabilities: [.view])))
        try scheduler.enqueue(control, attachmentID: nil)
        _ = try scheduler.nextFrame()
        let held = scheduler.controlByteCount
        #expect(held > 32_500)
        #expect(throws: RemoteOutputError.connectionOverflow) { try scheduler.enqueue(control, attachmentID: nil) }
        #expect(scheduler.isClosed)
        #expect(scheduler.controlByteCount == held)
        scheduler.cancel()
        #expect(scheduler.controlByteCount == 0 && scheduler.totalByteCount == 0)
        #expect(throws: RemoteOutputError.closed) { try scheduler.nextFrame() }
        #expect(throws: RemoteOutputError.closed) { try scheduler.enqueue(control, attachmentID: nil) }
    }

    @Test func attachmentOwnershipAndRemovalStayBounded() throws {
        var scheduler = RemoteOutputScheduler()
        let ids = [UUID(), UUID(), UUID()]
        for id in ids.prefix(2) {
            try scheduler.registerAttachment(id)
            try scheduler.enqueue(message(.delta(RemotePresentationDelta(session: reference, attachmentID: id, bytes: Data([65])))), attachmentID: id)
        }
        #expect(throws: RemoteOutputError.tooManyAttachments) {
            try scheduler.registerAttachment(ids[2])
        }
        #expect(throws: RemoteOutputError.attachmentMismatch) {
            try scheduler.enqueue(message(.delta(RemotePresentationDelta(session: reference, attachmentID: ids[0], bytes: Data([65])))), attachmentID: nil)
        }
        _ = try scheduler.nextFrame()
        scheduler.removeAttachment(ids[0])
        #expect(scheduler.presentationBytes(for: ids[0]) > 0)
        scheduler.completeWrite()
        #expect(scheduler.presentationBytes(for: ids[0]) == 0)
        scheduler.removeAttachment(ids[1])
        #expect(try scheduler.nextFrame() == nil && scheduler.totalByteCount == 0)
    }

    @Test func productionSizedHistoryUsesBulkBudgetAndAllowsControlProgress() throws {
        let record = try RemoteSessionDescriptor(reference: reference, title: String(repeating: "a", count: 256),
            groupDisplay: String(repeating: "g", count: 256), workingDirectoryDisplay: "/synthetic/project/subdirectory",
            activity: nil, process: .exited, exitCode: 0, createdAt: Date(timeIntervalSince1970: 0), lastActivityAt: Date(timeIntervalSince1970: 0))
        let page = try message(.history(.page(records: Array(repeating: record, count: 100), nextCursor: nil)))
        let encoded = try RemoteWireCodec.encode(page)
        #expect(encoded.count > 65_536 && encoded.count < 1_048_576)
        print("Synthetic 100-record history frame: \(encoded.count) encoded bytes")
        var scheduler = RemoteOutputScheduler()
        try scheduler.enqueue(page, attachmentID: nil)
        #expect(scheduler.bulkByteCount > 65_536 && scheduler.controlByteCount == 0)
        let ping = try message(.heartbeat(.ping(UUID())))
        try scheduler.enqueue(ping, attachmentID: nil)
        #expect(try scheduler.nextFrame().map { try RemoteMessage.decodeFrame($0.dropFirst(4)).payload } == ping.payload)
        scheduler.completeWrite()
        #expect(try scheduler.nextFrame().map { try RemoteMessage.decodeFrame($0.dropFirst(4)).payload } == page.payload)
        let held = scheduler.bulkByteCount
        #expect(held > 65_536)
        #expect(try scheduler.nextFrame() == nil)
        scheduler.cancel()
        #expect(scheduler.bulkByteCount == 0)
    }
    @Test func attachmentChurnRejectsStaleProducersAndRetainsActiveSlots() throws {
        var scheduler = RemoteOutputScheduler()
        func delta(_ id: UUID) throws -> RemoteMessage {
            try message(.delta(RemotePresentationDelta(session: reference, attachmentID: id, bytes: Data([65]))))
        }
        let activeID = UUID(), secondID = UUID()
        try scheduler.registerAttachment(activeID)
        try scheduler.enqueue(delta(activeID), attachmentID: activeID)
        _ = try scheduler.nextFrame()
        scheduler.removeAttachment(activeID)
        try scheduler.registerAttachment(secondID)
        #expect(throws: RemoteOutputError.tooManyAttachments) { try scheduler.registerAttachment(UUID()) }
        #expect(throws: RemoteOutputError.attachmentNotRegistered(activeID)) { try scheduler.enqueue(delta(activeID), attachmentID: activeID) }
        scheduler.completeWrite()
        scheduler.removeAttachment(secondID)
        for _ in 0..<300 {
            let id = UUID()
            try scheduler.registerAttachment(id)
            try scheduler.enqueue(delta(id), attachmentID: id)
            scheduler.removeAttachment(id)
            #expect(throws: RemoteOutputError.attachmentNotRegistered(id)) { try scheduler.enqueue(delta(id), attachmentID: id) }
        }
        #expect(scheduler.registeredAttachments.isEmpty)
        #expect(!scheduler.isClosed && scheduler.totalByteCount == 0)
    }

    @Test func rejectsMismatchedControlOwnershipAndKeepsOwnedOrder() throws {
        var scheduler = RemoteOutputScheduler()
        let id = UUID(), other = UUID(), snapshotID = UUID()
        try scheduler.registerAttachment(id)
        let chunk = try snapshot(id, id: snapshotID, index: 0, total: 2, count: 2, last: true)
        let ack = try message(.ack(.synchronized(attachmentID: id, snapshotID: snapshotID)))
        #expect(throws: RemoteOutputError.attachmentMismatch) { try scheduler.enqueue(ack, attachmentID: other) }
        try scheduler.enqueue(chunk, attachmentID: id)
        try scheduler.enqueue(ack, attachmentID: id)
        #expect(try scheduler.nextFrame().map { try RemoteMessage.decodeFrame($0.dropFirst(4)).payload } == chunk.payload)
        scheduler.completeWrite()
        #expect(try scheduler.nextFrame().map { try RemoteMessage.decodeFrame($0.dropFirst(4)).payload } == ack.payload)
        scheduler.cancel()
        #expect(scheduler.totalByteCount == 0)
    }

    @Test func rejectsOversizedDecodedChunksAndCollectionsBeforeDispatch() throws {
        let original = try snapshot(UUID(), id: UUID(), index: 0, total: 262_145, count: 262_144, last: false)
        var object = try #require(JSONSerialization.jsonObject(with: original.encodedFrame()) as? [String: Any])
        var payload = try #require(object["payload"] as? [String: Any])
        payload["bytes"] = Data(repeating: 65, count: 262_145).base64EncodedString()
        object["payload"] = payload
        let invalid = framed(try JSONSerialization.data(withJSONObject: object))
        var decoder = RemoteWireDecoder()
        #expect(throws: (any Error).self) { try appendInReadChunks(invalid, to: &decoder) }
        #expect(decoder.bufferedByteCount == 0)

        let record = try RemoteSessionDescriptor(reference: reference, title: "synthetic", groupDisplay: nil,
            workingDirectoryDisplay: "/synthetic", activity: nil, process: .running, exitCode: nil,
            createdAt: Date(timeIntervalSince1970: 0), lastActivityAt: Date(timeIntervalSince1970: 0))
        let catalogue = try message(.catalogue(.update(Array(repeating: record, count: 101))))
        var catalogueDecoder = RemoteWireDecoder()
        #expect(throws: RemoteWireError.excessiveCollection) {
            try appendInReadChunks(framed(catalogue.encodedFrame()), to: &catalogueDecoder)
        }
        let nested = "{\"ignored\":[" + Array(repeating: "0", count: 201).joined(separator: ",") + "]}"
        var countDecoder = RemoteWireDecoder()
        #expect(throws: RemoteWireError.excessiveCollection) { try countDecoder.append(framed(Data(nested.utf8))) }
    }

    @Test func snapshotOwnershipLastsUntilFinalWriteCompletion() throws {
        var scheduler = RemoteOutputScheduler()
        let id = UUID(), nextID = UUID()
        try scheduler.registerAttachment(id)
        try scheduler.registerAttachment(nextID)
        let first = try snapshot(id, id: UUID(), index: 0, total: 1, count: 1, last: true)
        let next = try snapshot(nextID, id: UUID(), index: 0, total: 1, count: 1, last: true)
        try scheduler.enqueue(first, attachmentID: id)
        #expect(throws: RemoteWireError.invalidSnapshot) { try scheduler.enqueue(next, attachmentID: nextID) }
        _ = try scheduler.nextFrame()
        scheduler.removeAttachment(id)
        #expect(throws: RemoteWireError.invalidSnapshot) { try scheduler.enqueue(next, attachmentID: nextID) }
        scheduler.completeWrite()
        try scheduler.enqueue(next, attachmentID: nextID)
        #expect(try scheduler.nextFrame().map { try RemoteMessage.decodeFrame($0.dropFirst(4)).payload } == next.payload)
        scheduler.cancel()
    }

    @Test func rejectsOversizedInputBeforeDispatchAndChangedConnectionIdentity() throws {
        let grant = ControlGrant(deviceID: try DeviceID(spkiSHA256: Data(repeating: 1, count: 32)),
            connectionID: connectionID, generation: generation, session: reference, attachmentID: UUID(),
            epoch: UUID(), nextInputSequence: 1)
        let input = try message(.input(RemoteInput(grant: grant, inputSequence: 1, event: .input(Data(repeating: 65, count: 65_536)))))
        let frame = try RemoteWireCodec.encode(input)
        print("Synthetic 64KiB input frame: \(frame.count) encoded bytes")
        #expect(frame.count > 87_380 && frame.count < 1_048_576)
        var good = RemoteWireDecoder()
        #expect(try appendInReadChunks(frame, to: &good) == [input])
        var object = try #require(JSONSerialization.jsonObject(with: input.encodedFrame()) as? [String: Any])
        var payload = try #require(object["payload"] as? [String: Any])
        payload["event"] = ["input": ["_0": Data(repeating: 65, count: 65_537).base64EncodedString()]]
        object["payload"] = payload
        let invalid = framed(try JSONSerialization.data(withJSONObject: object))
        var decoder = RemoteWireDecoder()
        #expect(throws: (any Error).self) { try appendInReadChunks(invalid, to: &decoder) }
        #expect(decoder.bufferedByteCount == 0)

        var identityDecoder = RemoteWireDecoder()
        _ = try identityDecoder.append(RemoteWireCodec.encode(message(.ack(.accepted))))
        let foreign = try RemoteMessage(requestID: UUID(), connectionID: UUID(), generation: generation,
            sequence: 2, payload: .ack(.accepted))
        #expect(throws: RemoteWireError.connectionChanged) { try identityDecoder.append(RemoteWireCodec.encode(foreign)) }
    }

    @Test func completedQueuedSnapshotCannotBeRestartedBeforeWrite() throws {
        let id = UUID()
        let first = try snapshot(id, id: UUID(), index: 0, total: 1, count: 1, last: true)
        var scheduler = RemoteOutputScheduler()
        try scheduler.registerAttachment(id)
        try scheduler.enqueue(first, attachmentID: id)
        #expect(throws: RemoteWireError.invalidSnapshot) { try scheduler.enqueue(first, attachmentID: id) }
    }

    @Test func fullInputUsesBulkBudgetAndLimitsDecodedGrantBytesUntilWriteCompletes() throws {
        var scheduler = RemoteOutputScheduler()
        let id = UUID()
        try scheduler.registerAttachment(id)
        let grant = ControlGrant(deviceID: try DeviceID(spkiSHA256: Data(repeating: 1, count: 32)),
            connectionID: connectionID, generation: generation, session: reference, attachmentID: id,
            epoch: UUID(), nextInputSequence: 1)
        func input(_ data: Data, _ sequence: UInt64) throws -> RemoteMessage {
            try message(.input(RemoteInput(grant: grant, inputSequence: sequence, event: .input(data))))
        }
        try scheduler.enqueue(input(Data(repeating: 65, count: 65_536), 41), attachmentID: id)
        #expect(scheduler.bulkByteCount > 65_536 && scheduler.controlByteCount == 0)
        let written = try #require(try scheduler.nextFrame())
        if case .input(let input) = try RemoteMessage.decodeFrame(written.dropFirst(4)).payload {
            #expect(input.inputSequence == 41)
        } else { Issue.record("Expected input") }
        #expect(throws: RemoteOutputError.inputOverflow) { try scheduler.enqueue(input(Data([66]), 42), attachmentID: id) }
        #expect(scheduler.isClosed && scheduler.bulkByteCount > 65_536)
        scheduler.completeWrite()
        #expect(scheduler.totalByteCount == 0)
    }

    @Test func inputEventsAreFIFOAndBoundedByCountAndPriorityUsesWireSequence() throws {
        var scheduler = RemoteOutputScheduler()
        let id = UUID()
        try scheduler.registerAttachment(id)
        let grant = ControlGrant(deviceID: try DeviceID(spkiSHA256: Data(repeating: 1, count: 32)),
            connectionID: connectionID, generation: generation, session: reference, attachmentID: id,
            epoch: UUID(), nextInputSequence: 1)
        let input = try message(.input(RemoteInput(grant: grant, inputSequence: 9, event: .focus(true))), sequence: 8)
        let resize = try message(.input(RemoteInput(grant: grant, inputSequence: 10, event: .resize(TerminalGrid(columns: 100, rows: 30)))), sequence: 3)
        try scheduler.enqueue(input, attachmentID: id)
        try scheduler.enqueue(resize, attachmentID: id)
        let ping = try message(.heartbeat(.ping(UUID())), sequence: 99)
        try scheduler.enqueue(ping, attachmentID: nil)
        let first = try RemoteMessage.decodeFrame(#require(try scheduler.nextFrame()).dropFirst(4))
        #expect(first.sequence == 1 && first.payload == ping.payload)
        scheduler.completeWrite()
        let second = try RemoteMessage.decodeFrame(#require(try scheduler.nextFrame()).dropFirst(4))
        #expect(second.sequence == 2 && second.payload == input.payload)
        scheduler.completeWrite()
        let third = try RemoteMessage.decodeFrame(#require(try scheduler.nextFrame()).dropFirst(4))
        #expect(third.sequence == 3 && third.payload == resize.payload)
        scheduler.completeWrite()
        for _ in 0..<256 { try scheduler.enqueue(input, attachmentID: id) }
        _ = try scheduler.nextFrame()
        #expect(throws: RemoteOutputError.inputOverflow) { try scheduler.enqueue(input, attachmentID: id) }
        #expect(scheduler.isClosed)
        scheduler.cancel()
    }

    @Test func bulkEncodedBudgetIncludesActiveWrites() throws {
        var scheduler = RemoteOutputScheduler()
        let page = try message(.preview(.lines(session: reference, lines: [String(repeating: "a", count: 400_000)])))
        try scheduler.enqueue(page, attachmentID: nil)
        _ = try scheduler.nextFrame()
        try scheduler.enqueue(page, attachmentID: nil)
        #expect(scheduler.bulkByteCount > 800_000 && scheduler.bulkByteCount <= 1_048_576)
        #expect(throws: RemoteOutputError.connectionOverflow) { try scheduler.enqueue(page, attachmentID: nil) }
        #expect(scheduler.bulkByteCount > 400_000)
        scheduler.cancel()
        #expect(scheduler.totalByteCount == 0)
    }

    @Test func locallyCancelledSnapshotAllowsAnotherAttachmentAndEOF() throws {
        let a = UUID(), b = UUID()
        let firstA = try snapshot(a, id: UUID(), index: 0, total: 4, count: 2, last: false)
        let completeB = try snapshot(b, id: UUID(), index: 0, total: 2, count: 2, last: true)
        var decoder = RemoteWireDecoder()
        #expect(try decoder.append(RemoteWireCodec.encode(firstA)) == [firstA])
        decoder.removeAttachment(a)
        #expect(try decoder.append(RemoteWireCodec.encode(completeB)) == [completeB])
        try decoder.finish()
    }

    @Test func unrelatedLocalCancellationPreservesSnapshotAndConnectionIdentity() throws {
        let a = UUID(), snapshotID = UUID()
        let first = try snapshot(a, id: snapshotID, index: 0, total: 4, count: 2, last: false)
        let last = try snapshot(a, id: snapshotID, index: 1, total: 4, count: 2, last: true)
        var decoder = RemoteWireDecoder()
        _ = try decoder.append(RemoteWireCodec.encode(first))
        decoder.removeAttachment(UUID())
        #expect(try decoder.append(RemoteWireCodec.encode(last)) == [last])
        decoder.removeAttachment(a)
        let foreign = try RemoteMessage(requestID: UUID(), connectionID: UUID(), generation: generation,
            sequence: 3, payload: .ack(.accepted))
        #expect(throws: RemoteWireError.connectionChanged) { try decoder.append(RemoteWireCodec.encode(foreign)) }
    }

    @Test func cancellationRetainsPartialFrameAndReturnsLateChunksForWireAccounting() throws {
        let a = UUID(), b = UUID(), aSnapshot = UUID()
        let firstA = try snapshot(a, id: aSnapshot, index: 0, total: 4, count: 2, last: false)
        let lateA = try snapshot(a, id: aSnapshot, index: 1, total: 4, count: 2, last: true)
        let completeB = try message(snapshot(b, id: UUID(), index: 0, total: 2, count: 2, last: true).payload, sequence: 3)
        let frameA = try RemoteWireCodec.encode(lateA)
        let frameB = try RemoteWireCodec.encode(completeB)
        for split in 1..<frameA.count {
            var decoder = RemoteWireDecoder(deferPresentationValidation: true)
            let initial = try decoder.append(RemoteWireCodec.encode(firstA))
            #expect(try decoder.validatePresentation(#require(initial.first), activeAttachmentIDs: [a]))
            #expect(try decoder.append(frameA.prefix(split)).isEmpty)
            let buffered = decoder.bufferedByteCount
            decoder.removeAttachment(a)
            #expect(decoder.bufferedByteCount == buffered)
            let parsed = try decoder.append(frameA.dropFirst(split) + frameB)
            #expect(parsed == [lateA, completeB])
            #expect(parsed.map(\.sequence) == [2, 3])
            #expect(try !decoder.validatePresentation(parsed[0], activeAttachmentIDs: [b]))
            #expect(try decoder.validatePresentation(parsed[1], activeAttachmentIDs: [b]))
            try decoder.finish()
        }
        var truncated = RemoteWireDecoder(deferPresentationValidation: true)
        _ = try truncated.append(frameA.prefix(2))
        truncated.removeAttachment(a)
        #expect(truncated.bufferedByteCount == 2)
        #expect(throws: RemoteWireError.truncatedFrame) { try truncated.finish() }
    }

    @Test func lateCancelledChunksCannotDisturbCurrentSnapshotOrBypassValidation() throws {
        let a = UUID(), b = UUID(), aSnapshot = UUID(), bSnapshot = UUID()
        let firstA = try snapshot(a, id: aSnapshot, index: 0, total: 4, count: 2, last: false)
        let lateA = try snapshot(a, id: aSnapshot, index: 1, total: 4, count: 2, last: true)
        let firstB = try snapshot(b, id: bSnapshot, index: 0, total: 4, count: 2, last: false)
        let lastB = try snapshot(b, id: bSnapshot, index: 1, total: 4, count: 2, last: true)
        var decoder = RemoteWireDecoder(deferPresentationValidation: true)
        for parsed in try decoder.append(RemoteWireCodec.encode(firstA)) {
            #expect(try decoder.validatePresentation(parsed, activeAttachmentIDs: [a]))
        }
        decoder.removeAttachment(a)
        for parsed in try decoder.append(RemoteWireCodec.encode(firstB)) {
            #expect(try decoder.validatePresentation(parsed, activeAttachmentIDs: [b]))
        }
        for parsed in try decoder.append(RemoteWireCodec.encode(lateA)) {
            #expect(try !decoder.validatePresentation(parsed, activeAttachmentIDs: [b]))
        }
        for parsed in try decoder.append(RemoteWireCodec.encode(lastB)) {
            #expect(try decoder.validatePresentation(parsed, activeAttachmentIDs: [b]))
        }
        try decoder.finish()

        var invalid = RemoteWireDecoder(deferPresentationValidation: true)
        for parsed in try invalid.append(RemoteWireCodec.encode(firstB)) {
            _ = try invalid.validatePresentation(parsed, activeAttachmentIDs: [b])
        }
        let wrongB = try snapshot(b, id: bSnapshot, index: 2, total: 4, count: 2, last: true)
        let wrong = try invalid.append(RemoteWireCodec.encode(wrongB))
        #expect(throws: RemoteWireError.invalidSnapshot) {
            try invalid.validatePresentation(#require(wrong.first), activeAttachmentIDs: [b])
        }
        #expect(throws: RemoteWireError.closed) { try invalid.append(Data()) }
        var malformed = RemoteWireDecoder(deferPresentationValidation: true)
        #expect(throws: (any Error).self) { try malformed.append(framed(Data("{}".utf8))) }
    }

    @Test func decoderAttachmentChurnHasNoHistoricalCancellationLimit() throws {
        var decoder = RemoteWireDecoder(deferPresentationValidation: true)
        for _ in 0..<300 {
            let id = UUID()
            let first = try snapshot(id, id: UUID(), index: 0, total: 4, count: 2, last: false)
            let parsed = try decoder.append(RemoteWireCodec.encode(first))
            #expect(try decoder.validatePresentation(#require(parsed.first), activeAttachmentIDs: [id]))
            decoder.removeAttachment(id)
        }
        let ping = try message(.heartbeat(.ping(UUID())))
        let parsed = try decoder.append(RemoteWireCodec.encode(ping))
        #expect(parsed == [ping])
        #expect(try decoder.validatePresentation(#require(parsed.first), activeAttachmentIDs: []))
        try decoder.finish()
    }

    @Test func deferredValidationHandlesCoalescedAttachmentThenFirstSnapshotChunk() throws {
        let id = UUID(), snapshotID = UUID()
        let attachment = RemoteAttachment(session: reference, attachmentID: id, grid: try TerminalGrid(columns: 80, rows: 24),
            snapshotID: snapshotID, baselineSequence: 0)
        let attached = try message(.attach(.attached(attachment)), sequence: 1)
        let first = try message(snapshot(id, id: snapshotID, index: 0, total: 4, count: 2, last: false).payload, sequence: 2)
        let last = try message(snapshot(id, id: snapshotID, index: 1, total: 4, count: 2, last: true).payload, sequence: 3)
        var decoder = RemoteWireDecoder(deferPresentationValidation: true)
        var active: Set<UUID> = []
        var accepted: [RemoteMessage] = []
        for parsed in try decoder.append(RemoteWireCodec.encode(attached) + RemoteWireCodec.encode(first)) {
            if case .attach(.attached(let value)) = parsed.payload { active.insert(value.attachmentID) }
            if try decoder.validatePresentation(parsed, activeAttachmentIDs: active) { accepted.append(parsed) }
        }
        #expect(accepted == [attached, first])
        #expect(throws: RemoteWireError.truncatedSnapshot) {
            var incomplete = decoder
            try incomplete.finish()
        }
        for parsed in try decoder.append(RemoteWireCodec.encode(last)) {
            if try decoder.validatePresentation(parsed, activeAttachmentIDs: active) { accepted.append(parsed) }
        }
        #expect(accepted == [attached, first, last])
        try decoder.finish()
    }
    @Test func deferredValidationRequiresDispatchBeforeEOFAndBoundsCurrentRegistry() throws {
        let ping = try message(.heartbeat(.ping(UUID())))
        var pending = RemoteWireDecoder(deferPresentationValidation: true)
        _ = try pending.append(RemoteWireCodec.encode(ping))
        #expect(throws: RemoteWireError.unvalidatedFrames) { try pending.finish() }

        var excessive = RemoteWireDecoder(deferPresentationValidation: true)
        let parsed = try excessive.append(RemoteWireCodec.encode(ping))
        #expect(throws: RemoteWireError.excessiveCollection) {
            try excessive.validatePresentation(#require(parsed.first), activeAttachmentIDs: [UUID(), UUID(), UUID()])
        }
        #expect(throws: RemoteWireError.closed) { try excessive.append(Data()) }

        var automatic = RemoteWireDecoder()
        _ = try automatic.append(RemoteWireCodec.encode(ping))
        #expect(throws: RemoteWireError.invalidValidationState) {
            try automatic.validatePresentation(ping, activeAttachmentIDs: [])
        }
    }

    // MARK: - Dormant T1 snapshot continuity

    private func continuityTransition(_ attachment: UUID, predecessor: PassiveStreamPosition?,
                                      successor: PassiveStreamPosition) throws -> RemoteMessage {
        try message(.continuityTransition(SnapshotLifetimeTransition(
            session: reference, attachmentID: attachment, predecessor: predecessor, successor: successor)))
    }

    private func appliedSnapshot(_ attachment: UUID, applied: PassiveStreamPosition,
                                 sequence: UInt64 = 1) throws -> RemoteMessage {
        try message(.appliedSnapshot(AppliedSnapshot(
            session: reference, attachmentID: attachment, applied: applied)), sequence: sequence)
    }

    @Test func roundTripsDormantContinuityRecordsThroughFraming() throws {
        let attachment = UUID(), predecessorID = UUID(), successorID = UUID()
        let predecessor = PassiveStreamPosition(attachmentID: attachment, snapshotID: predecessorID, position: 3)
        let successor = PassiveStreamPosition(attachmentID: attachment, snapshotID: successorID, position: 5)
        let transition = try continuityTransition(attachment, predecessor: predecessor, successor: successor)
        let applied = try appliedSnapshot(attachment, applied: successor, sequence: 2)
        let initial = try continuityTransition(attachment, predecessor: nil,
            successor: PassiveStreamPosition(attachmentID: attachment, snapshotID: successorID, position: 1))
        #expect(transition.payload == .continuityTransition(SnapshotLifetimeTransition(
            session: reference, attachmentID: attachment, predecessor: predecessor, successor: successor)))
        #expect(applied.payload == .appliedSnapshot(AppliedSnapshot(
            session: reference, attachmentID: attachment, applied: successor)))

        let bytes = try RemoteWireCodec.encode(transition) + RemoteWireCodec.encode(applied)
        for split in [0, 1, 4, 7, bytes.count / 2, bytes.count - 1, bytes.count] {
            var decoder = RemoteWireDecoder()
            let parsed = try decoder.append(bytes.prefix(split)) + decoder.append(bytes.dropFirst(split))
            #expect(parsed == [transition, applied])
            try decoder.finish()
        }
        var chunks = RemoteWireDecoder()
        #expect(try appendInReadChunks(bytes, to: &chunks) == [transition, applied])
        #expect(try RemoteMessage.decodeFrame(initial.encodedFrame()) == initial)
        try chunks.finish()
    }

    @Test func rejectsMalformedContinuityRecordsBeforeDispatch() throws {
        let attachment = UUID(), predecessorID = UUID(), successorID = UUID()
        let successor = PassiveStreamPosition(attachmentID: attachment, snapshotID: successorID, position: 5)
        let transition = try continuityTransition(attachment,
            predecessor: PassiveStreamPosition(attachmentID: attachment, snapshotID: predecessorID, position: 3),
            successor: successor)
        func tampered(_ message: RemoteMessage,
                      mutate: (inout [String: Any]) throws -> Void) throws -> Data {
            var object = try #require(JSONSerialization.jsonObject(with: message.encodedFrame()) as? [String: Any])
            var payload = try #require(object["payload"] as? [String: Any])
            try mutate(&payload)
            object["payload"] = payload
            return framed(try JSONSerialization.data(withJSONObject: object))
        }
        let cases: [(Data) throws -> Void] = [
            { data in var decoder = RemoteWireDecoder(); #expect(throws: (any Error).self) { try decoder.append(data) }; #expect(decoder.bufferedByteCount == 0) },
        ]
        let malformed: [Data] = [
            try tampered(transition) { payload in
                var value = try #require(payload["successor"] as? [String: Any])
                value["position"] = 0
                payload["successor"] = value
            },
            try tampered(transition) { payload in
                var value = try #require(payload["predecessor"] as? [String: Any])
                value["position"] = 5
                payload["predecessor"] = value
            },
            try tampered(transition) { payload in
                var value = try #require(payload["predecessor"] as? [String: Any])
                value["snapshotID"] = successorID.uuidString
                payload["predecessor"] = value
            },
            try tampered(transition) { payload in
                var value = try #require(payload["predecessor"] as? [String: Any])
                value["attachmentID"] = UUID().uuidString
                payload["predecessor"] = value
            },
            try tampered(try appliedSnapshot(attachment, applied: successor)) { payload in
                var value = try #require(payload["applied"] as? [String: Any])
                value["position"] = 0
                payload["applied"] = value
            },
            try tampered(try appliedSnapshot(attachment, applied: successor)) { payload in
                var value = try #require(payload["applied"] as? [String: Any])
                value["attachmentID"] = UUID().uuidString
                payload["applied"] = value
            }
        ]
        for data in malformed { try cases[0](data) }
        // A complete, well-formed transition still decodes at the same boundary.
        var valid = RemoteWireDecoder()
        #expect(try valid.append(RemoteWireCodec.encode(transition)) == [transition])
        try valid.finish()
    }

    @Test func continuityRecordsBindAppliedSnapshotIdentityAndBounds() throws {
        var scheduler = RemoteOutputScheduler()
        let attachment = UUID(), other = UUID(), successorID = UUID()
        try scheduler.registerAttachment(attachment)
        let successor = PassiveStreamPosition(attachmentID: attachment, snapshotID: successorID, position: 1)
        let binding = AppliedSnapshot(session: reference, attachmentID: attachment, applied: successor)
        let transition = try continuityTransition(attachment, predecessor: nil, successor: successor)
        let applied = try appliedSnapshot(attachment, applied: successor, sequence: 2)
        #expect(throws: RemoteOutputError.attachmentMismatch) {
            try scheduler.enqueue(transition, attachmentID: other)
        }
        let otherTransition = try continuityTransition(other, predecessor: nil,
            successor: PassiveStreamPosition(attachmentID: other, snapshotID: successorID, position: 1))
        #expect(throws: RemoteOutputError.attachmentNotRegistered(other)) {
            try scheduler.enqueue(otherTransition, attachmentID: other)
        }
        try scheduler.enqueue(transition, attachmentID: attachment)
        try scheduler.enqueue(applied, attachmentID: attachment)
        #expect(scheduler.controlByteCount > 0 && scheduler.bulkByteCount == 0)
        #expect(scheduler.presentationBytes(for: attachment) == 0)
        let first = try RemoteMessage.decodeFrame(#require(try scheduler.nextFrame()).dropFirst(4))
        #expect(first.payload == transition.payload)
        scheduler.completeWrite()
        let second = try RemoteMessage.decodeFrame(#require(try scheduler.nextFrame()).dropFirst(4))
        #expect(second.payload == applied.payload)
        scheduler.completeWrite()
        // A transition is not a snapshot chunk and must not open snapshot ownership that
        // would reject another attachment's complete snapshot.
        try scheduler.registerAttachment(other)
        try scheduler.enqueue(transition, attachmentID: attachment)
        try scheduler.enqueue(snapshot(other, id: UUID(), index: 0, total: 1, count: 1, last: true),
                              attachmentID: other)
        scheduler.removeAttachment(attachment)
        #expect(throws: RemoteOutputError.attachmentNotRegistered(attachment)) {
            try scheduler.enqueue(applied, attachmentID: attachment)
        }
        scheduler.cancel()

        // The applied-snapshot binding travels on request-control and input; a mismatched
        // attachment or Host session is rejected at the contract boundary before dispatch.
        let device = try DeviceID(spkiSHA256: Data(repeating: 1, count: 32))
        let grant = ControlGrant(deviceID: device, connectionID: connectionID, generation: generation,
                                 session: reference, attachmentID: attachment, epoch: UUID(),
                                 nextInputSequence: 1)
        let wrongSession = AppliedSnapshot(
            session: RemoteSessionReference(hostID: UUID(), terminalID: reference.terminalID),
            attachmentID: attachment, applied: successor)
        let wrongAttachment = AppliedSnapshot(
            session: reference, attachmentID: other, applied: successor)
        for wrong in [wrongSession, wrongAttachment] {
            let request = ControlRequest(id: UUID(), deviceID: device, connectionID: connectionID,
                                         generation: generation, session: reference,
                                         attachmentID: attachment, appliedSnapshot: wrong)
            #expect(throws: RemoteContractError.invalidPayload) {
                try message(.requestControl(request))
            }
            let input = RemoteInput(grant: grant, inputSequence: 1, event: .focus(true),
                                    appliedSnapshot: wrong)
            #expect(throws: RemoteContractError.invalidPayload) {
                try message(.input(input))
            }
        }
        // Exact matching binding is admitted, and snapshot application is still not input.
        let boundInput = RemoteInput(grant: grant, inputSequence: 1, event: .focus(true),
                                     appliedSnapshot: binding)
        _ = try message(.input(boundInput))
        #expect(binding.applied.snapshotID == successorID && binding.applied.position == 1)
    }

    @Test func appliedSnapshotAcknowledgementIsNotInputAdmission() throws {
        var scheduler = RemoteOutputScheduler()
        let attachment = UUID()
        try scheduler.registerAttachment(attachment)
        let grant = ControlGrant(deviceID: try DeviceID(spkiSHA256: Data(repeating: 1, count: 32)),
            connectionID: connectionID, generation: generation, session: reference,
            attachmentID: attachment, epoch: UUID(), nextInputSequence: 1)
        let focus = try message(.input(RemoteInput(grant: grant, inputSequence: 1, event: .focus(true))))
        for _ in 0..<RemoteOutputScheduler.maximumInputEvents {
            try scheduler.enqueue(focus, attachmentID: attachment)
        }
        let applied = try appliedSnapshot(attachment,
            applied: PassiveStreamPosition(attachmentID: attachment, snapshotID: UUID(), position: 1))
        // The snapshot application is control metadata, not an input event; enqueueing it at
        // the exact input event cap must not overflow or admit any input.
        try scheduler.enqueue(applied, attachmentID: attachment)
        #expect(scheduler.controlByteCount > 0)
        #expect(throws: RemoteOutputError.inputOverflow) {
            try scheduler.enqueue(focus, attachmentID: attachment)
        }
        #expect(scheduler.isClosed)
        scheduler.cancel()
    }

}
