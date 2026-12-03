#if os(macOS)
import Foundation
import Observation
import MuxHavenCore
import MuxHavenHost

/// Existing owner-only remote-control administration. Remote peers never call these methods;
/// the model only forwards explicit local owner decisions.
protocol DeviceAccessAdmin: Sendable {
    func remoteControlStatus(for owner: HostReference) async throws -> RemoteControlStatus
    func approveRemoteControl(_ request: ControlRequest) async throws
    func denyRemoteControl(_ request: ControlRequest) async throws
    func reclaimRemoteControl(_ terminal: HostedTerminalReference) async throws
}
extension RemoteTerminalHost: DeviceAccessAdmin {}

/// Passive read of the exact active managed owner's LAN sharing status. It never
/// resolves, connects to, starts or replaces a Host; a missing already-connected
/// owner is reported, not guessed.
protocol LANSharingStatusReading: Sendable {
    func lanSharingStatusOfActiveConnectedOwner() async throws -> LANSharingStatus
}
extension MultiplexedTerminalHost: LANSharingStatusReading {}

/// Presentation slice for owner side of remote access. It owns no pairing, sharing listener,
/// or device store: those require owner/gateway/RPC/service wiring on another slice.
@MainActor @Observable
final class DeviceAccessModel {
    private let admin: (any DeviceAccessAdmin)?
    /// Passive LAN sharing evidence. It is replaced, never created, by a status read.
    var sharing: (any LANSharingStatusReading)?
    let owner: HostReference?
    private(set) var status: RemoteControlStatus?
    private(set) var sharingStatus: LANSharingStatus?
    private(set) var sharingProblem: String?
    private(set) var sharingBusy = false
    private(set) var busy = false
    var error: String?
    init(admin: (any DeviceAccessAdmin)?, owner: HostReference,
         sharing: (any LANSharingStatusReading)? = nil) {
        self.admin = admin; self.owner = owner; self.sharing = sharing
    }
    /// Display-only LAN sharing status. This model owns no sharing, pairing or
    /// listener decision, so it starts no Host and mutates nothing.
    init(sharing: (any LANSharingStatusReading)?) {
        admin = nil; owner = nil; self.sharing = sharing
    }
    func refresh() async {
        guard let admin, let owner, !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do { receive(try await admin.remoteControlStatus(for: owner)) }
        catch let failure {
            error = failure as? RemoteControlAccessError == .unsupported
                ? Strings.remoteUnsupported : Strings.deviceOperationFailed
        }
    }
    /// Read the exact already-connected managed owner's status once. A missing
    /// connection, an older Host or a stale owner is reported, never resolved.
    func refreshSharing() async {
        guard let sharing, !sharingBusy else { return }
        sharingBusy = true; sharingProblem = nil
        defer { sharingBusy = false }
        do {
            sharingStatus = try await sharing.lanSharingStatusOfActiveConnectedOwner()
        } catch let failure {
            sharingStatus = nil
            sharingProblem = (failure as? DeviceAdministrationError) == .unsupported
                ? Strings.remoteUnsupported : Strings.lanSharingUnavailableDetail
        }
    }
    func receive(_ value: RemoteControlStatus) {
        guard let owner, value.owner == owner else {
            error = Strings.deviceOperationFailed
            return
        }
        status = value
    }
    func controllers(for id: DeviceID) -> [ActiveDeviceController] {
        status?.activeControllers.filter { $0.identity.deviceID == id } ?? []
    }
    func approve(_ approval: DeviceControlApproval) async {
        guard let current = status?.pendingControl.first(where: { $0.request == approval.request && $0.currentController == approval.currentController && $0.expiresInSeconds > 0 }),
              let admin else {
            error = Strings.staleConsent
            return
        }
        guard current.request == approval.request else { return }
        await perform { try await admin.approveRemoteControl(approval.request) }
    }
    func deny(_ approval: DeviceControlApproval) async {
        guard status?.pendingControl.contains(where: { $0.request == approval.request && $0.expiresInSeconds > 0 }) == true,
              let admin else {
            error = Strings.staleConsent
            return
        }
        await perform { try await admin.denyRemoteControl(approval.request) }
    }
    func reclaim(_ controller: ActiveDeviceController) async {
        guard let status, status.activeControllers.contains(controller), let admin else {
            error = Strings.staleConsent
            return
        }
        await perform { try await admin.reclaimRemoteControl(.init(host: status.owner, terminalID: controller.session.terminalID)) }
    }
    private func perform(_ operation: () async throws -> Void) async {
        guard !busy else { return }; busy = true; error = nil; defer { busy = false }
        do { try await operation() } catch {
            self.error = Strings.deviceOperationFailed
        }
    }
}
#endif
