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
/// owner is reported, not guessed. The owner travels with the value so a
/// response whose owner changed in flight is never published as current.
protocol LANSharingStatusReading: Sendable {
    func lanSharingStatusOfActiveConnectedOwner() async throws -> OwnedLANSharingStatus
}
extension MultiplexedTerminalHost: LANSharingStatusReading {}

/// Presentation slice for owner side of remote access. It owns no pairing, sharing listener,
/// or device store: those require owner/gateway/RPC/service wiring on another slice.
@MainActor @Observable
final class DeviceAccessModel {
    private let admin: (any DeviceAccessAdmin)?
    /// Passive LAN sharing evidence. It is replaced, never created, by a status read.
    var sharing: (any LANSharingStatusReading)?
    /// Existing published owner evidence, read on the main actor. It is the
    /// app's already-refreshed active-owner identity, never a new endpoint
    /// probe, selection read or polling worker.
    private let publishedOwner: @MainActor () -> HostReference?
    @ObservationIgnored private var sharingEvidenceRevision = UUID()
    let owner: HostReference?
    private(set) var status: RemoteControlStatus?
    private(set) var sharingStatus: LANSharingStatus?
    private(set) var sharingOwner: HostReference?
    private(set) var sharingProblem: String?
    private(set) var sharingBusy = false
    private(set) var busy = false
    var error: String?
    init(admin: (any DeviceAccessAdmin)?, owner: HostReference,
         sharing: (any LANSharingStatusReading)? = nil,
         publishedOwner: @escaping @MainActor () -> HostReference? = { nil }) {
        self.admin = admin; self.owner = owner; self.sharing = sharing
        self.publishedOwner = publishedOwner
    }
    /// Display-only LAN sharing status. This model owns no sharing, pairing or
    /// listener decision, so it starts no Host and mutates nothing.
    init(sharing: (any LANSharingStatusReading)?,
         publishedOwner: @escaping @MainActor () -> HostReference? = { nil }) {
        admin = nil; owner = nil; self.sharing = sharing
        self.publishedOwner = publishedOwner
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
    /// connection, an older Host, a stale owner or a selection/generation
    /// change races this read are reported, never resolved. The published
    /// owner is revalidated before the send and before publishing so an old
    /// response can never render the previous Host as current.
    func refreshSharing() async {
        guard let sharing, !sharingBusy else { return }
        sharingBusy = true; sharingProblem = nil
        defer { sharingBusy = false }
        let expected = publishedOwner()
        if let displayed = sharingOwner, displayed != expected {
            sharingStatus = nil; sharingOwner = nil
        }
        guard expected != nil else {
            sharingStatus = nil; sharingOwner = nil
            sharingProblem = Strings.lanSharingUnavailableDetail
            return
        }
        let revision = sharingEvidenceRevision
        do {
            let read = try await sharing.lanSharingStatusOfActiveConnectedOwner()
            guard revision == sharingEvidenceRevision else { return }
            guard publishedOwner() == read.owner, read.owner == expected else {
                // A response racing selection or a generation change is
                // superseded: keep no old evidence and report unavailable.
                sharingStatus = nil; sharingOwner = nil
                sharingProblem = Strings.lanSharingUnavailableDetail
                return
            }
            sharingStatus = read.status
            sharingOwner = read.owner
        } catch let failure {
            guard revision == sharingEvidenceRevision else { return }
            sharingStatus = nil; sharingOwner = nil
            sharingProblem = (failure as? DeviceAdministrationError) == .unsupported
                ? Strings.remoteUnsupported : Strings.lanSharingUnavailableDetail
        }
    }
    /// A durable selection or owner-generation change invalidates the display
    /// and any in-flight read, even if the same owner IDs later reappear.
    func invalidateSharingEvidence() {
        sharingEvidenceRevision = UUID()
        guard sharingBusy || sharingStatus != nil else { return }
        sharingStatus = nil; sharingOwner = nil
        sharingProblem = Strings.lanSharingUnavailableDetail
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
