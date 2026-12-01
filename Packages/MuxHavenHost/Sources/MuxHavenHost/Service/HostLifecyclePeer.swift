import Foundation
import MuxHavenCore

/// Owner-qualified lifecycle operations used only after both peers advertise
/// Host lifecycle and record-transfer revision 1. Maintenance operations also
/// require maintenance revision 1. Unlike ordinary catalogue access, these
/// operations can stop a source process and must never infer a successful end
/// from absence, disconnection or a new generation.
public protocol HostLifecyclePeer: TerminalHost {
    /// The owning catalogue's minimal reviewed context, not raw argv,
    /// environment, terminal output, bridge identity or service leases.
    func reviewForUpgrade(recordID: SessionRecordID,
                          restoration: HostRestoration?) async throws -> HostRecreateContext
    /// Acknowledged normal source end plus required owned-service cleanup.
    func endForUpgrade(_ plan: HostUpgradePlan) async throws -> HostSourceEndReceipt
    /// Idempotent target-side import of one exact reviewed authorization.
    func importForUpgrade(_ authorization: HostRecreateAuthorization,
                          operationID: UUID) async throws -> HostUpgradeStatus
    /// Durable operation outcome after a lost reply, double click or restart.
    func upgradeStatus(_ operationID: UUID) async throws -> HostUpgradeStatus
    /// Atomically gate new allocations, verify this Host has no live/pending/
    /// cleanup/attachment work, then persist a durable retirement receipt.
    func prepareRetirement(expected: HostReference) async throws -> HostRetirementReceipt
    /// Execute one exact reviewed maintenance effect. Duplicates observe the
    /// same durable effect; transport loss never cancels admitted work.
    func endForMaintenance(_ request: HostMaintenanceEndRequest) async throws
        -> HostMaintenanceEffectStatus
    /// Read-only durable evidence. It may query a retained effect from an older
    /// generation of this same Host ID, but never admits or executes.
    func maintenanceStatus(_ identity: HostMaintenanceEffectIdentity) async throws
        -> HostMaintenanceEffectStatus
}
