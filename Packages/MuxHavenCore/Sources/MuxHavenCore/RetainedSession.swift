import Foundation

/// One workbench entry; each recovered PTY receives a different TerminalSessionID.
public struct SessionRecordID: Hashable, Codable, Sendable {
    public let rawValue: UUID
    public init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
}

public struct SessionMetadata: Codable, Equatable, Sendable {
    public var group: GroupKey?
    public var customName: String?
    public var pinned: Bool
    public var read: ReadState

    public init(group: GroupKey? = nil, customName: String? = nil, pinned: Bool = false, read: ReadState = ReadState()) {
        self.group = group; self.customName = customName; self.pinned = pinned; self.read = read
    }
}

public enum SessionRetentionReason: String, Codable, Sendable {
    case naturalExit, userEnded, quit, interrupted, failedToStart
}

public struct RetainedSession: Codable, Equatable, Sendable {
    public var id: SessionRecordID
    public var generation: UUID
    public var terminal: TerminalSession
    public var revision: UInt64

    public init(id: SessionRecordID = SessionRecordID(), generation: UUID, terminal: TerminalSession, revision: UInt64 = 0) {
        self.id = id; self.generation = generation; self.terminal = terminal; self.revision = revision
        self.terminal.recordID = id
        if self.terminal.metadata == nil { self.terminal.metadata = SessionMetadata() }
    }
}

/// Field mutations preserve status observations that arrive while the GUI is saving.
public enum SessionMetadataMutation: Codable, Equatable, Sendable {
    case rename(String?), pin(Bool), group(GroupKey), initializeGroup(GroupKey)
    case acknowledge(unreadSince: Date?, attentionSequence: UInt64)

    public func apply(to metadata: inout SessionMetadata, activity: HarnessActivity?) {
        switch self {
        case .rename(let name):
            let value = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            metadata.customName = value?.isEmpty == false ? String(value!.prefix(256)) : nil
        case .pin(let value): metadata.pinned = value
        case .group(let value): metadata.group = value
        case .initializeGroup(let value): if metadata.group == nil { metadata.group = value }
        case .acknowledge(let since, let sequence):
            if metadata.read.unreadSince == since { metadata.read.unreadSince = nil }
            let current = activity?.status.attentionSequence ?? sequence
            metadata.read.readAttentionSequence = max(metadata.read.readAttentionSequence, min(current, sequence))
            if current <= sequence { metadata.read.attentionNoticedAt = nil }
        }
    }
}
