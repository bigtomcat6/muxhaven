import Foundation

public enum RemoteProtocolLimits {
    public static let version = 1
    public static let invitationLifetime: TimeInterval = 120
    public static let controlRequestLifetime: TimeInterval = 30
    public static let heartbeatInterval: TimeInterval = 5
    public static let heartbeatTimeout: TimeInterval = 20
    public static let maximumFrameBytes = 1_048_576
    public static let maximumInputBytes = 65_536
    public static let maximumSnapshotChunkBytes = 262_144
    public static let maximumSnapshotBytes = 67_108_864
    public static let maximumSnapshotsInProgress = 1
    public static let maximumPresentationQueueBytes = 1_048_576
    public static let maximumInputQueueBytes = 65_536
    public static let maximumClients = 4
    public static let maximumAttachmentsPerClient = 2
    public static let maximumHistoryRecords = 100
    public static let maximumPreviewLines = 200
    public static let maximumLabelBytes = 256
}

public struct RemoteCapabilities: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let view = Self(rawValue: 1 << 0)
    public static let requestControl = Self(rawValue: 1 << 1)
    /// Dormant snapshot-continuity negotiation bit. A peer that does not set this must never
    /// send or accept `continuityTransition` / `appliedSnapshot` payloads; the gateway rejects
    /// them as invalid messages on unnegotiated connections. The existing envelope sequence and
    /// `baselineSequence` remain unrelated wire counters and are not reused as producer positions.
    public static let snapshotContinuity = Self(rawValue: 1 << 2)
}

/// Identifies one snapshot lifetime on a specific attachment. `position` is the producer's own
/// monotonic passive-stream counter, distinct from the resequenced envelope sequence and from
/// `RemoteAttachment.baselineSequence`. It never resets inside one attachment lifetime.
public struct PassiveStreamPosition: Equatable, Hashable, Codable, Sendable {
    public let attachmentID: UUID
    public let snapshotID: UUID
    public let position: UInt64
    public init(attachmentID: UUID, snapshotID: UUID, position: UInt64) {
        self.attachmentID = attachmentID
        self.snapshotID = snapshotID
        self.position = position
    }
}

/// Describes the exact predecessor/successor snapshot lifetimes at a continuity transition.
/// Carried only inside the dormant `continuityTransition` payload; a connection that did not
/// negotiate `snapshotContinuity` rejects it. The fields are fixed-size, so the existing frame
/// and snapshot declaration bounds already bound this record.
public struct SnapshotLifetimeTransition: Equatable, Hashable, Codable, Sendable {
    public let session: RemoteSessionReference
    public let attachmentID: UUID
    public let predecessor: PassiveStreamPosition?
    public let successor: PassiveStreamPosition
    public init(session: RemoteSessionReference, attachmentID: UUID,
                predecessor: PassiveStreamPosition?, successor: PassiveStreamPosition) {
        self.session = session
        self.attachmentID = attachmentID
        self.predecessor = predecessor
        self.successor = successor
    }
}

/// Client acknowledgement that a specific snapshot was applied, or proof attached to a control
/// request/input that the sender applied that snapshot. It is never an input admission: a future
/// input lane resumes only at this exact applied position, and snapshot application is never
/// promoted to accepted input. It carries exact attachment/Host session identity so the Host can
/// bind future input and control to the proven reset.
public struct AppliedSnapshot: Equatable, Hashable, Codable, Sendable {
    public let session: RemoteSessionReference
    public let attachmentID: UUID
    public let applied: PassiveStreamPosition
    public init(session: RemoteSessionReference, attachmentID: UUID, applied: PassiveStreamPosition) {
        self.session = session
        self.attachmentID = attachmentID
        self.applied = applied
    }
}

/// Connection ID and runtime generation are in the containing envelope.
public struct RemoteHello: Equatable, Codable, Sendable {
    public let minimumVersion: Int
    public let maximumVersion: Int
    public let hostID: UUID
    public let build: RuntimeBuildIdentity
    public let capabilities: RemoteCapabilities
    public init(minimumVersion: Int, maximumVersion: Int, hostID: UUID, build: RuntimeBuildIdentity, capabilities: RemoteCapabilities) {
        self.minimumVersion = minimumVersion; self.maximumVersion = maximumVersion
        self.hostID = hostID; self.build = build; self.capabilities = capabilities
    }
}

public enum RemoteCatalogue: Equatable, Codable, Sendable {
    case subscribe
    case update([RemoteSessionDescriptor])
    case request(cursor: String)
    case page(revision: UUID, records: [RemoteSessionDescriptor], nextCursor: String?)
}
public enum RemoteHistory: Equatable, Codable, Sendable {
    case request(cursor: String?, limit: Int)
    case page(records: [RemoteSessionDescriptor], nextCursor: String?)
}
public enum RemotePreview: Equatable, Codable, Sendable {
    case request(session: RemoteSessionReference, lines: Int)
    case lines(session: RemoteSessionReference, lines: [String])
}
public enum RemoteAttach: Equatable, Codable, Sendable {
    case request(session: RemoteSessionReference)
    case attached(RemoteAttachment)
}
public struct RemoteAttachmentReference: Equatable, Codable, Sendable {
    public let session: RemoteSessionReference
    public let attachmentID: UUID
    public init(session: RemoteSessionReference, attachmentID: UUID) { self.session = session; self.attachmentID = attachmentID }
}

/// Every new attachment is read-only. It is usable for input only after snapshot synchronization
/// and a separately issued current control grant.
public struct RemoteAttachment: Equatable, Codable, Sendable {
    public let session: RemoteSessionReference
    public let attachmentID: UUID
    public let grid: TerminalGrid
    public let snapshotID: UUID
    public let baselineSequence: UInt64
    public init(session: RemoteSessionReference, attachmentID: UUID, grid: TerminalGrid, snapshotID: UUID, baselineSequence: UInt64) {
        self.session = session; self.attachmentID = attachmentID; self.grid = grid
        self.snapshotID = snapshotID; self.baselineSequence = baselineSequence
    }
}

/// Canonical presentation bytes, not PTY output. Receiver validates total/chunk ordering before
/// applying a complete reset. One snapshot may be in progress per connection.
public struct RemoteSnapshotChunk: Equatable, Codable, Sendable {
    public let session: RemoteSessionReference
    public let attachmentID: UUID
    public let snapshotID: UUID
    public let grid: TerminalGrid
    public let chunkIndex: Int
    public let totalBytes: Int
    public let bytes: Data
    public let isLast: Bool
    public init(session: RemoteSessionReference, attachmentID: UUID, snapshotID: UUID, grid: TerminalGrid,
                chunkIndex: Int, totalBytes: Int, bytes: Data, isLast: Bool) {
        self.session = session; self.attachmentID = attachmentID; self.snapshotID = snapshotID; self.grid = grid
        self.chunkIndex = chunkIndex; self.totalBytes = totalBytes; self.bytes = bytes; self.isLast = isLast
    }
}
public struct RemotePresentationDelta: Equatable, Codable, Sendable {
    public let session: RemoteSessionReference
    public let attachmentID: UUID
    public let bytes: Data
    public init(session: RemoteSessionReference, attachmentID: UUID, bytes: Data) {
        self.session = session; self.attachmentID = attachmentID; self.bytes = bytes
    }
}
public enum RemoteAcknowledgement: Equatable, Codable, Sendable {
    case accepted
    case controlGranted(ControlGrant)
    case synchronized(attachmentID: UUID, snapshotID: UUID)
    /// Accepted input sequence does not establish completion of a shell command.
    case input(attachmentID: UUID, epoch: UUID, acceptedSequence: UInt64)
}
public enum RemoteHeartbeat: Equatable, Codable, Sendable { case ping(UUID), pong(UUID) }

/// Explicit version-1 allowlist. No local Host operation or authorization context is encoded.
/// TLS/trust state, live generation, attachment synchronization, epochs and expected sequences
/// remain authoritative at the Host; these wire assertions cannot confer permissions.
public struct RemoteMessage: Equatable, Codable, Sendable {
    public enum Payload: Equatable, Sendable {
        case hello(RemoteHello), catalogue(RemoteCatalogue), history(RemoteHistory), preview(RemotePreview)
        case attach(RemoteAttach), detach(RemoteAttachmentReference), snapshot(RemoteSnapshotChunk), delta(RemotePresentationDelta)
        case requestControl(ControlRequest), release(ControlGrant), input(RemoteInput)
        case continuityTransition(SnapshotLifetimeTransition)
        case appliedSnapshot(AppliedSnapshot)
        case ack(RemoteAcknowledgement), heartbeat(RemoteHeartbeat), error(RemoteConnectionFailure)
    }
    public let version: Int
    public let requestID: UUID
    public let connectionID: UUID
    public let generation: UUID
    public let sequence: UInt64
    public let payload: Payload

    public init(version: Int = RemoteProtocolLimits.version, requestID: UUID, connectionID: UUID, generation: UUID, sequence: UInt64, payload: Payload) throws {
        guard version == RemoteProtocolLimits.version else { throw RemoteContractError.unsupportedVersion }
        self.version = version; self.requestID = requestID; self.connectionID = connectionID
        self.generation = generation; self.sequence = sequence; self.payload = payload
        try validatePayload()
    }

    /// Transport must check its length prefix before allocation, then call this before decoding.
    public static func decodeFrame(_ data: Data) throws -> RemoteMessage {
        guard data.count <= RemoteProtocolLimits.maximumFrameBytes else { throw RemoteContractError.invalidPayload }
        return try JSONDecoder().decode(Self.self, from: data)
    }
    public func encodedFrame() throws -> Data {
        let bytes = try JSONEncoder().encode(self)
        guard bytes.count <= RemoteProtocolLimits.maximumFrameBytes else { throw RemoteContractError.invalidPayload }
        return bytes
    }

    private enum Tag: String, Codable {
        case hello, catalogue, history, preview, attach, detach, snapshot, delta
        case requestControl = "request-control"
        case continuityTransition = "continuity-transition"
        case appliedSnapshot = "applied-snapshot"
        case release, input, ack, heartbeat, error
    }
    private enum CodingKeys: String, CodingKey { case version, requestID, connectionID, generation, sequence, tag, payload }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let tag = try values.decode(Tag.self, forKey: .tag)
        let payload: Payload
        switch tag {
        case .hello: payload = .hello(try values.decode(RemoteHello.self, forKey: .payload))
        case .catalogue: payload = .catalogue(try values.decode(RemoteCatalogue.self, forKey: .payload))
        case .history: payload = .history(try values.decode(RemoteHistory.self, forKey: .payload))
        case .preview: payload = .preview(try values.decode(RemotePreview.self, forKey: .payload))
        case .attach: payload = .attach(try values.decode(RemoteAttach.self, forKey: .payload))
        case .detach: payload = .detach(try values.decode(RemoteAttachmentReference.self, forKey: .payload))
        case .snapshot: payload = .snapshot(try values.decode(RemoteSnapshotChunk.self, forKey: .payload))
        case .delta: payload = .delta(try values.decode(RemotePresentationDelta.self, forKey: .payload))
        case .requestControl: payload = .requestControl(try values.decode(ControlRequest.self, forKey: .payload))
        case .continuityTransition: payload = .continuityTransition(try values.decode(SnapshotLifetimeTransition.self, forKey: .payload))
        case .appliedSnapshot: payload = .appliedSnapshot(try values.decode(AppliedSnapshot.self, forKey: .payload))
        case .release: payload = .release(try values.decode(ControlGrant.self, forKey: .payload))
        case .input: payload = .input(try values.decode(RemoteInput.self, forKey: .payload))
        case .ack: payload = .ack(try values.decode(RemoteAcknowledgement.self, forKey: .payload))
        case .heartbeat: payload = .heartbeat(try values.decode(RemoteHeartbeat.self, forKey: .payload))
        case .error: payload = .error(try values.decode(RemoteConnectionFailure.self, forKey: .payload))
        }
        try self.init(version: values.decode(Int.self, forKey: .version), requestID: values.decode(UUID.self, forKey: .requestID),
                      connectionID: values.decode(UUID.self, forKey: .connectionID), generation: values.decode(UUID.self, forKey: .generation),
                      sequence: values.decode(UInt64.self, forKey: .sequence), payload: payload)
    }

    public func encode(to encoder: any Encoder) throws {
        try validatePayload()
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version); try values.encode(requestID, forKey: .requestID)
        try values.encode(connectionID, forKey: .connectionID); try values.encode(generation, forKey: .generation)
        try values.encode(sequence, forKey: .sequence)
        func encode<T: Encodable>(_ tag: Tag, _ payload: T) throws {
            try values.encode(tag, forKey: .tag); try values.encode(payload, forKey: .payload)
        }
        switch payload {
        case .hello(let value): try encode(.hello, value)
        case .catalogue(let value): try encode(.catalogue, value)
        case .history(let value): try encode(.history, value)
        case .preview(let value): try encode(.preview, value)
        case .attach(let value): try encode(.attach, value)
        case .detach(let value): try encode(.detach, value)
        case .snapshot(let value): try encode(.snapshot, value)
        case .delta(let value): try encode(.delta, value)
        case .requestControl(let value): try encode(.requestControl, value)
        case .continuityTransition(let value): try encode(.continuityTransition, value)
        case .appliedSnapshot(let value): try encode(.appliedSnapshot, value)
        case .release(let value): try encode(.release, value)
        case .input(let value): try encode(.input, value)
        case .ack(let value): try encode(.ack, value)
        case .heartbeat(let value): try encode(.heartbeat, value)
        case .error(let value): try encode(.error, value)
        }
    }

    private func validatePayload() throws {
        guard sequence > 0 else { throw RemoteContractError.invalidPayload }
        func require(_ condition: Bool) throws {
            guard condition else { throw RemoteContractError.invalidPayload }
        }
        func validateGrant(_ grant: ControlGrant) throws {
            try require(grant.connectionID == connectionID && grant.generation == generation)
            try require(grant.nextInputSequence > 0 && grant.permissions.rawValue & ~RemoteControlPermissions.all.rawValue == 0)
        }
        switch payload {
        case .hello(let hello):
            try require(hello.minimumVersion > 0 && hello.maximumVersion >= hello.minimumVersion)
        case .catalogue(.request(let cursor)):
            try require(!cursor.isEmpty && cursor.utf8.count <= 128)
        case .catalogue(.page(_, let records, let cursor)):
            try require(records.count <= RemoteProtocolLimits.maximumHistoryRecords && (cursor?.utf8.count ?? 0) <= 128)
        case .history(.request(let cursor, let limit)):
            try require((1...RemoteProtocolLimits.maximumHistoryRecords).contains(limit) && (cursor?.utf8.count ?? 0) <= 128)
        case .history(.page(let records, let cursor)):
            try require(records.count <= RemoteProtocolLimits.maximumHistoryRecords && (cursor?.utf8.count ?? 0) <= 128)
        case .preview(.request(_, let lines)):
            try require((1...RemoteProtocolLimits.maximumPreviewLines).contains(lines))
        case .preview(.lines(_, let lines)):
            try require(lines.count <= RemoteProtocolLimits.maximumPreviewLines)
        case .snapshot(let chunk):
            try require((0...RemoteProtocolLimits.maximumSnapshotBytes).contains(chunk.totalBytes))
            try require(chunk.bytes.count <= RemoteProtocolLimits.maximumSnapshotChunkBytes && chunk.bytes.count <= chunk.totalBytes)
            try require(chunk.chunkIndex >= 0 && chunk.chunkIndex < max(1, chunk.totalBytes))
            try require(chunk.totalBytes == 0 ? chunk.bytes.isEmpty && chunk.chunkIndex == 0 && chunk.isLast : !chunk.bytes.isEmpty)
            if chunk.chunkIndex == 0 && chunk.isLast { try require(chunk.bytes.count == chunk.totalBytes) }
        case .delta(let delta):
            try require(delta.bytes.count <= RemoteProtocolLimits.maximumFrameBytes)
        case .release(let grant), .ack(.controlGranted(let grant)):
            try validateGrant(grant)
        case .input(let input):
            try validateGrant(input.grant)
            try require(input.inputSequence > 0)
            switch input.event {
            case .input(let bytes):
                try require(bytes.count <= RemoteProtocolLimits.maximumInputBytes && input.grant.permissions.contains(.input))
            case .focus:
                try require(input.grant.permissions.contains(.focus))
            case .resize:
                try require(input.grant.permissions.contains(.resize))
            }
            try validateSnapshotBinding(input.appliedSnapshot, attachmentID: input.grant.attachmentID, session: input.grant.session)
        case .requestControl(let request):
            try require(request.connectionID == connectionID && request.generation == generation)
            try validateSnapshotBinding(request.appliedSnapshot, attachmentID: request.attachmentID, session: request.session)
        case .continuityTransition(let transition):
            try validateContinuityTransition(transition)
        case .appliedSnapshot(let acknowledgement):
            try validateAppliedSnapshot(acknowledgement)
        case .catalogue, .attach, .detach, .ack, .heartbeat, .error:
            break
        }
    }

    private func validateSnapshotBinding(_ binding: AppliedSnapshot?, attachmentID: UUID, session: RemoteSessionReference) throws {
        guard let binding else { return }
        guard binding.attachmentID == attachmentID, binding.session == session else {
            throw RemoteContractError.invalidPayload
        }
        try validateAppliedPosition(binding.applied, attachmentID: attachmentID)
    }

    private func validateContinuityTransition(_ transition: SnapshotLifetimeTransition) throws {
        try validateAppliedPosition(transition.successor, attachmentID: transition.attachmentID)
        guard let predecessor = transition.predecessor else {
            // A first lifetime starts at the producer's initial passive position. This is the
            // existing per-attachment producer semantics, not the envelope sequence.
            guard transition.successor.position == 1 else { throw RemoteContractError.invalidPayload }
            return
        }
        try validateAppliedPosition(predecessor, attachmentID: transition.attachmentID)
        guard predecessor.position < transition.successor.position,
              predecessor.snapshotID != transition.successor.snapshotID else {
            throw RemoteContractError.invalidPayload
        }
    }

    private func validateAppliedSnapshot(_ acknowledgement: AppliedSnapshot) throws {
        try validateAppliedPosition(acknowledgement.applied, attachmentID: acknowledgement.attachmentID)
    }

    private func validateAppliedPosition(_ position: PassiveStreamPosition, attachmentID: UUID) throws {
        guard position.attachmentID == attachmentID, position.position > 0 else {
            throw RemoteContractError.invalidPayload
        }
    }
}
