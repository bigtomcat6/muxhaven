import Foundation

public struct SSEEvent: Equatable, Sendable {
    public var event: String?
    public var data: String
    public var id: String?

    public init(event: String?, data: String, id: String?) {
        self.event = event
        self.data = data
        self.id = id
    }
}

public struct SSEDecoder: Sendable {
    /// Lets an authoritative monitor report loss instead of silently continuing after overflow.
    public private(set) var discardedEventCount: UInt64 = 0
    /// Bounded count of completed SSE comment lines. A comment is liveness evidence on
    /// an authenticated stream, never a provider event or status payload.
    public private(set) var commentLineCount: UInt64 = 0
    private let maximumEventBytes: Int
    private var eventBytes = 0
    private var line: [UInt8] = []
    private var data: [UInt8] = []
    private var event: String?
    private var pendingID: String?
    private var lastID: String?
    private var dropping = false
    private var lineHasBytes = false
    private var skipLF = false
    private var countSkippedLF = false
    private var firstLine = true

    /// Caps wire bytes between blank lines, including all fields, comments and their
    /// line endings (both CRLF bytes), but not the blank separator. Nonpositive caps drop all events.
    public init(maximumEventBytes: Int = 1_048_576) {
        self.maximumEventBytes = max(0, maximumEventBytes)
    }

    /// Retains only bounded parser state, never a raw stream log. No EOF flush is implied.
    public mutating func feed(_ bytes: Data) -> [SSEEvent] {
        var events: [SSEEvent] = []
        for byte in bytes {
            if skipLF {
                skipLF = false
                if byte == 0x0a {
                    if countSkippedLF { countByte() }
                    continue
                }
            }
            if byte == 0x0d || byte == 0x0a {
                countSkippedLF = lineHasBytes
                if lineHasBytes {
                    countByte()
                    if !dropping { parseLine() }
                } else {
                    if !dropping {
                        if let pendingID { lastID = pendingID }
                        if !data.isEmpty {
                            events.append(SSEEvent(event: event, data: String(decoding: data.dropLast(), as: UTF8.self), id: lastID))
                        }
                    }
                    clearEvent()
                    eventBytes = 0
                    dropping = false
                }
                firstLine = false
                line.removeAll(keepingCapacity: true)
                lineHasBytes = false
                skipLF = byte == 0x0d
            } else {
                lineHasBytes = true
                countByte()
                if !dropping { line.append(byte) }
            }
        }
        return events
    }

    private mutating func countByte() {
        guard !dropping else { return }
        guard eventBytes < maximumEventBytes else {
            discardedEventCount &+= 1
            dropping = true
            line.removeAll()
            clearEvent()
            return
        }
        eventBytes += 1
    }

    private mutating func clearEvent() {
        data.removeAll()
        event = nil
        pendingID = nil
    }

    private mutating func parseLine() {
        var content = line[...]
        if firstLine && content.starts(with: [0xef, 0xbb, 0xbf]) { content = content.dropFirst(3) }
        let colon = content.firstIndex(of: 0x3a) ?? content.endIndex
        // A line starting with ':' is an SSE comment. It is bounded by the same frame
        // cap as data and only advances a monotonic liveness counter.
        if colon == content.startIndex, content.endIndex != content.startIndex {
            commentLineCount &+= 1
            return
        }
        let field = String(decoding: content[..<colon], as: UTF8.self)
        var value = colon == content.endIndex ? content[content.endIndex...] : content[content.index(after: colon)...]
        if value.first == 0x20 { value = value.dropFirst() }
        switch field {
        case "data":
            data.append(contentsOf: value)
            data.append(0x0a)
        case "event":
            event = value.isEmpty ? nil : String(decoding: value, as: UTF8.self)
        case "id":
            if !value.contains(0) { pendingID = String(decoding: value, as: UTF8.self) }
        default:
            break
        }
    }
}
