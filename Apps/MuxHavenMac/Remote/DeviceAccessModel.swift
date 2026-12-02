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

/// Presentation slice for owner side of remote access. It owns no pairing, sharing listener,
/// or device store: those require owner/gateway/RPC/service wiring on another slice.
@MainActor @Observable
final class DeviceAccessModel {
    private let admin: (any DeviceAccessAdmin)?
    let owner: HostReference
    private(set) var status: RemoteControlStatus?
    private(set) var busy = false
    var error: String?
    init(admin: (any DeviceAccessAdmin)?, owner: HostReference) { self.admin = admin; self.owner = owner }
    func refresh() async {
        guard let admin, !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do { receive(try await admin.remoteControlStatus(for: owner)) }
        catch let failure {
            error = failure as? RemoteControlAccessError == .unsupported
                ? Strings.remoteUnsupported : Strings.deviceOperationFailed
        }
    }
    func receive(_ value: RemoteControlStatus) {
        guard value.owner == owner else {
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
