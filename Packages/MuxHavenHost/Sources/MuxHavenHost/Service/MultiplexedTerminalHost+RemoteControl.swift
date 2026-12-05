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

extension MultiplexedTerminalHost {
    public func lanSharingStatusOfActiveConnectedOwner() async throws -> OwnedLANSharingStatus {
        // The negotiated administration wire is reliable, not passive. Neither
        // end can abandon a partially written frame on the shared stream.
        throw DeviceAdministrationError.unavailable
    }
}
#endif
