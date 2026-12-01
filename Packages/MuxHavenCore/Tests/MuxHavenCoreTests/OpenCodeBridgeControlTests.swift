import Foundation
import Testing
@testable import MuxHavenCore

struct OpenCodeBridgeControlTests {
    @Test func framedHelloUsesPlainIdentities() throws {
        let terminal = TerminalSessionID(), bridge = UUID()
        let message = OpenCodeBridgeControlMessage.hello(terminalID: terminal, bridgeID: bridge, providerVersion: "2.2.0", ownerPID: 123)
        let data = try OpenCodeBridgeControlWire.encode(message)
        let length = data.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        #expect(length == data.count - 4)
        let payload = Data(data.dropFirst(4))
        let object = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        let body = try #require(object["body"] as? [String: Any])
        #expect(body["terminalID"] as? String == terminal.rawValue.uuidString)
        #expect(try OpenCodeBridgeControlWire.decode(payload) == message)
        #expect(message.allowed(from: .plugin))
        #expect(!message.allowed(from: .host))
    }
    @Test func rejectsUnknownRevisionTagAndOversizePayload() throws {
        for text in [#"{"revision":2,"type":"hello","body":{}}"#,
                     #"{"revision":1,"type":"execute","body":{}}"#] {
            #expect(throws: (any Error).self) { try OpenCodeBridgeControlWire.decode(Data(text.utf8)) }
        }
        let data = try OpenCodeBridgeControlWire.encode(.cancel(commandID: UUID(), sequence: 1))
        var payload = Data(data.dropFirst(4))
        payload.append(Data(repeating: 32, count: 4096 - payload.count))
        #expect(try OpenCodeBridgeControlWire.decode(payload).allowed(from: .host))
        payload.append(32)
        #expect(throws: (any Error).self) { try OpenCodeBridgeControlWire.decode(payload) }
    }
    @Test func operationsRoundTripWithoutIndicesOrWrappedIDs() throws {
        let bridge = UUID()
        let key = OpenCodeAttentionKey(bridgeID: bridge, kind: .permission, requestID: "req", sessionID: .init("ses-child"))
        let operations: [OpenCodeTabOperation] = [.select(.init("ses-a")), .new, .close(.init("ses-a")),
            .move(sessionID: .init("ses-a"), before: .init("ses-b")), .move(sessionID: .init("ses-a"), before: nil), .reopen,
            .focusAttention(.init(bridgeID: bridge, scopeGeneration: 1, key: key))]
        for operation in operations {
            let message = OpenCodeBridgeControlMessage.command(.init(id: UUID(), bridgeID: bridge, layoutGeneration: 1, sequence: 1, operation: operation))
            let frame = try OpenCodeBridgeControlWire.encode(message)
            #expect(try OpenCodeBridgeControlWire.decode(Data(frame.dropFirst(4))) == message)
            #expect(!String(decoding: frame.dropFirst(4), as: UTF8.self).contains("rawValue"))
        }
    }
}
