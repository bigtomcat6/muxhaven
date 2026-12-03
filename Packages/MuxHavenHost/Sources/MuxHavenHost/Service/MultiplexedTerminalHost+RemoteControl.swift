#if canImport(Darwin)
import Foundation
import MuxHavenCore

/// Owner-qualified control administration for the multi-owner facade.
///
/// A bare terminal UUID or the directory's active pointer is never authority:
/// status, approvals and reclaim address the exact `(hostID, generation)` that
/// produced or owns the work. A retained or successor owner with the same
/// terminal ID is refused instead of substituting.
extension MultiplexedTerminalHost: RemoteControlAdministrationHost {
    public func remoteControlStatus(for owner: HostReference) async throws -> RemoteControlStatus {
        let peer = try await exactOwnerPeer(owner)
        guard let administration = peer as? any RemoteControlAdministrationHost else {
            throw RemoteControlAccessError.unsupported
        }
        let status = try await administration.remoteControlStatus(for: owner)
        guard status.owner == owner else { throw RemoteControlAccessError.wrongOwner }
        return status
    }

    public func approveRemoteControl(_ request: ControlRequest) async throws {
        let owner = HostReference(hostID: request.session.hostID,
                                  generation: request.generation)
        let peer = try await exactOwnerPeer(owner)
        guard let administration = peer as? any RemoteControlAdministrationHost else {
            throw RemoteControlAccessError.unsupported
        }
        try await administration.approveRemoteControl(request)
    }

    public func denyRemoteControl(_ request: ControlRequest) async throws {
        let owner = HostReference(hostID: request.session.hostID,
                                  generation: request.generation)
        let peer = try await exactOwnerPeer(owner)
        guard let administration = peer as? any RemoteControlAdministrationHost else {
            throw RemoteControlAccessError.unsupported
        }
        try await administration.denyRemoteControl(request)
    }

    public func reclaimRemoteControl(_ terminal: HostedTerminalReference) async throws {
        let peer = try await exactOwnerPeer(terminal.host)
        guard let administration = peer as? any RemoteControlAdministrationHost else {
            throw RemoteControlAccessError.unsupported
        }
        try await administration.reclaimRemoteControl(terminal)
    }

    /// Resolve a live, non-retired runtime with exactly this Host ID and
    /// generation. The active pointer is deliberately not consulted.
    private func exactOwnerPeer(_ owner: HostReference) async throws
        -> any HostLifecyclePeer {
        guard !stopped else { throw TerminalHostError.notRunning }
        let snapshot: HostDirectorySnapshot
        do { snapshot = try await directory.snapshot() }
        catch { throw TerminalHostError.launchFailed(HostLifecycleIssue.storageUnavailable.rawValue) }
        guard !stopped,
              let record = snapshot.runtimes.first(where: {
                  $0.hostID == owner.hostID && $0.phase != .retired
              }) else {
            throw RemoteControlAccessError.wrongOwner
        }
        let entry = try await self.owner(for: record)
        guard !stopped,
              entry.record.hostID == owner.hostID,
              entry.info.hostID == owner.hostID,
              entry.info.generation == owner.generation else {
            throw RemoteControlAccessError.wrongOwner
        }
        return entry.peer
    }
}

/// Owner-qualified passive LAN status for the multi-owner facade. It only
/// consults an already-authenticated, already-connected owner: a status read
/// never connects, starts a service, activates a candidate or substitutes the
/// active pointer or a retired owner. A missing cached connection is
/// unavailable, and the peer's negotiated revision and sending-generation
/// guard still decide whether a frame is sent.
extension MultiplexedTerminalHost: LANSharingAdministrationHost {
    public func lanSharingStatus(for owner: HostReference) async throws -> LANSharingStatus {
        guard !stopped else { throw DeviceAdministrationError.unavailable }
        let snapshot: HostDirectorySnapshot
        do { snapshot = try await directory.snapshot() }
        catch { throw DeviceAdministrationError.unavailable }
        guard !stopped,
              let record = snapshot.runtimes.first(where: {
                  $0.hostID == owner.hostID && $0.phase != .retired
              }),
              let entry = connected[record.key],
              entry.record.hostID == owner.hostID,
              entry.info.hostID == owner.hostID else {
            throw DeviceAdministrationError.unavailable
        }
        guard entry.info.generation == owner.generation else {
            throw RemoteControlAccessError.wrongOwner
        }
        guard let administration = entry.peer as? any LANSharingAdministrationHost else {
            throw DeviceAdministrationError.unsupported
        }
        // Prove the cached route is still open without reconnecting. A closed
        // client reports nil here; status must never wait for or start a Host.
        guard let live = await entry.peer.runtimeInfo(),
              live.hostID == owner.hostID,
              live.generation == owner.generation else {
            throw DeviceAdministrationError.unavailable
        }
        guard !stopped,
              let current = connected[record.key],
              current.info.hostID == owner.hostID,
              current.info.generation == owner.generation else {
            throw DeviceAdministrationError.unavailable
        }
        return try await administration.lanSharingStatus(for: owner)
    }

    /// Passive status of the directory's published active owner, but only when
    /// its exact generation is already connected. It never connects, starts a
    /// service or falls back to another owner; an absent cached route is
    /// unavailable.
    public func lanSharingStatusOfActiveConnectedOwner() async throws -> LANSharingStatus {
        guard !stopped else { throw DeviceAdministrationError.unavailable }
        let snapshot: HostDirectorySnapshot
        do { snapshot = try await directory.snapshot() }
        catch { throw DeviceAdministrationError.unavailable }
        guard let active = snapshot.active,
              let record = snapshot.runtimes.first(where: {
                  $0.key == active && $0.phase != .retired
              }),
              let entry = connected[record.key],
              entry.record.hostID == record.hostID,
              entry.info.hostID == record.hostID,
              let generation = entry.info.generation else {
            throw DeviceAdministrationError.unavailable
        }
        return try await lanSharingStatus(for: HostReference(hostID: record.hostID,
                                                             generation: generation))
    }
}
#endif
