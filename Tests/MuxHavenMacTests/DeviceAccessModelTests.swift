#if os(macOS)
import Foundation
import AppKit
import SwiftUI
import SwiftTerm
import Testing
import MuxHavenCore
import MuxHavenHost
@testable import MuxHavenMac
@MainActor @Suite(.serialized)
struct DeviceAccessModelTests {
    @Test func currentControlRequestIsApprovedAndStaleSnapshotIsRejected() async throws {
        let admin = DeviceAdminFixture(owner: HostReference(hostID: UUID(), generation: UUID()))
        let model = DeviceAccessModel(admin: admin, owner: admin.owner)
        let peer = try DeviceID(spkiSHA256: Data(repeating: 3, count: 32))
        let reference = RemoteSessionReference(hostID: admin.owner.hostID, terminalID: TerminalSessionID())
        let current = DeviceControlApproval(request: ControlRequest(
            id: UUID(), deviceID: peer, connectionID: UUID(), generation: admin.owner.generation,
            session: reference, attachmentID: UUID()), currentController: nil, expiresInSeconds: 30)
        let next = DeviceControlApproval(request: ControlRequest(
            id: UUID(), deviceID: peer, connectionID: UUID(), generation: admin.owner.generation,
            session: reference, attachmentID: UUID()), currentController: nil, expiresInSeconds: 30)
        model.receive(RemoteControlStatus(owner: admin.owner, sharingEnabled: false, pendingControl: [current]))
        model.receive(RemoteControlStatus(owner: admin.owner, sharingEnabled: false, pendingControl: [next]))
        await model.approve(current)
        #expect(await admin.approved.isEmpty)
        #expect(model.error == Strings.staleConsent)
        model.error = nil
        await model.approve(next)
        #expect(await admin.approved == [next.request.id])
        #expect(model.error == nil)
    }
    @Test func denyRequiresCurrentPendingRequest() async throws {
        let admin = DeviceAdminFixture(owner: HostReference(hostID: UUID(), generation: UUID()))
        let model = DeviceAccessModel(admin: admin, owner: admin.owner)
        let peer = try DeviceID(spkiSHA256: Data(repeating: 4, count: 32))
        let reference = RemoteSessionReference(hostID: admin.owner.hostID, terminalID: TerminalSessionID())
        let request = ControlRequest(
            id: UUID(), deviceID: peer, connectionID: UUID(), generation: admin.owner.generation,
            session: reference, attachmentID: UUID())
        let expired = DeviceControlApproval(request: request, currentController: nil, expiresInSeconds: 0)
        model.receive(RemoteControlStatus(owner: admin.owner, sharingEnabled: false, pendingControl: [expired]))
        await model.deny(expired)
        #expect(await admin.denied.isEmpty)
        #expect(model.error == Strings.staleConsent)
    }
    @Test func activeControllersAreMatchedByAuthoritativeRoster() throws {
        let admin = DeviceAdminFixture(owner: HostReference(hostID: UUID(), generation: UUID()))
        let model = DeviceAccessModel(admin: admin, owner: admin.owner)
        let peer = try DeviceID(spkiSHA256: Data(repeating: 1, count: 32))
        let controller = ActiveDeviceController(session: .init(hostID: UUID(), terminalID: TerminalSessionID()),
            identity: .init(deviceID: peer, connectionID: UUID(), attachmentID: UUID(), epoch: UUID()))
        model.receive(RemoteControlStatus(owner: admin.owner, sharingEnabled: false, activeControllers: [controller]))
        #expect(model.controllers(for: peer) == [controller])
        let other = try DeviceID(spkiSHA256: Data(repeating: 2, count: 32))
        #expect(model.controllers(for: other).isEmpty)
    }
    @Test func reclaimTargetsExactOwnerTerminal() async throws {
        let owner = HostReference(hostID: UUID(), generation: UUID())
        let admin = DeviceAdminFixture(owner: owner)
        let model = DeviceAccessModel(admin: admin, owner: owner)
        let terminalID = TerminalSessionID()
        let controller = ActiveDeviceController(session: .init(hostID: owner.hostID, terminalID: terminalID),
            identity: .init(deviceID: try DeviceID(spkiSHA256: Data(repeating: 5, count: 32)), connectionID: UUID(), attachmentID: UUID(), epoch: UUID()))
        model.receive(RemoteControlStatus(owner: owner, sharingEnabled: false, activeControllers: [controller]))
        await model.reclaim(controller)
        #expect(await admin.reclaimed == [terminalID])
        let wrong = HostReference(hostID: owner.hostID, generation: UUID())
        let wrongModel = DeviceAccessModel(admin: admin, owner: wrong)
        wrongModel.receive(RemoteControlStatus(owner: owner, sharingEnabled: false, activeControllers: [controller]))
        await wrongModel.reclaim(controller)
        #expect(wrongModel.error == Strings.staleConsent)
    }
    @Test func receivedStatusOwnerMismatchIsRejected() async throws {
        let admin = DeviceAdminFixture(owner: HostReference(hostID: UUID(), generation: UUID()))
        let model = DeviceAccessModel(admin: admin, owner: admin.owner)
        model.receive(RemoteControlStatus(owner: HostReference(hostID: UUID(), generation: UUID()), sharingEnabled: false))
        #expect(model.error == Strings.deviceOperationFailed)
    }

    @Test func sharingStatusPublishesOnlyWhatTheRunningOwnerReports() async throws {
        let reader = LANSharingReaderFixture()
        await reader.setResult(.success(LANSharingStatus(
            interface: "en0", address: "192.0.2.10", availability: .disabled)))
        let model = DeviceAccessModel(sharing: reader)
        await model.refreshSharing()
        #expect(model.sharingStatus?.interface == "en0")
        #expect(model.sharingStatus?.availability == .disabled)
        #expect(model.sharingProblem == nil)
        // The status surface is passive: the model performs exactly one read
        // and starts nothing else.
        #expect(await reader.reads == 1)
    }

    @Test func sharingStatusAbsenceIsReportedNotFollowedByAConnect() async throws {
        let reader = LANSharingReaderFixture()
        await reader.setResult(.failure(DeviceAdministrationError.unavailable))
        let model = DeviceAccessModel(sharing: reader)
        await model.refreshSharing()
        #expect(model.sharingStatus == nil)
        #expect(model.sharingProblem == Strings.lanSharingUnavailableDetail)
        #expect(await reader.reads == 1)
    }

    @Test func sharingStatusUnsupportedHostIsNamedAsUnsupported() async throws {
        let reader = LANSharingReaderFixture()
        await reader.setResult(.failure(DeviceAdministrationError.unsupported))
        let model = DeviceAccessModel(sharing: reader)
        await model.refreshSharing()
        #expect(model.sharingStatus == nil)
        #expect(model.sharingProblem == Strings.remoteUnsupported)
    }

    @Test func sharingStatusStaleOwnerClearsPreviouslyPublishedStatus() async throws {
        let reader = LANSharingReaderFixture()
        await reader.setResult(.success(LANSharingStatus(interface: "en0", availability: .disabled)))
        let model = DeviceAccessModel(sharing: reader)
        await model.refreshSharing()
        #expect(model.sharingStatus != nil)
        // A later refusal for a different/stale owner must not keep showing the
        // previous owner's sharing as current.
        await reader.setResult(.failure(RemoteControlAccessError.wrongOwner))
        await model.refreshSharing()
        #expect(model.sharingStatus == nil)
        #expect(model.sharingProblem == Strings.lanSharingUnavailableDetail)
    }

    @Test func concurrentSharingRefreshesDoNotOverlapOrInventASecondRead() async throws {
        let reader = LANSharingReaderFixture()
        await reader.setGate(AsyncGateFixture())
        let gate = try #require(await reader.gate)
        let model = DeviceAccessModel(sharing: reader)
        let first = Task { await model.refreshSharing() }
        await reader.waitForReads(1)
        let second = Task { await model.refreshSharing() }
        await Task.yield()
        #expect(await reader.reads == 1)
        gate.open()
        await first.value
        await second.value
        #expect(await reader.reads == 1)
        #expect(model.sharingBusy == false)
    }

    @Test func passiveSurfaceIsInstalledOnlyForAReadyManagedReader() async throws {
        let model = AppModel(host: UnavailableTerminalHost(reason: Strings.hostAuthenticating), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test", build: "1") })
        model.installPassiveLANSharingSurface()
        // A non-managed endpoint must not gain a status surface that could
        // resolve, connect to or replace a Host.
        #expect(model.deviceAccess == nil)
    }
}

/// A read-only stand-in for the already-connected managed owner. It never
/// connects anywhere; it records how many status reads were attempted.
final actor LANSharingReaderFixture: LANSharingStatusReading {
    private(set) var reads = 0
    private var result: Result<LANSharingStatus, any Error> = .failure(DeviceAdministrationError.unavailable)
    private(set) var gate: AsyncGateFixture?

    func setResult(_ value: Result<LANSharingStatus, any Error>) { result = value }
    func setGate(_ value: AsyncGateFixture?) { gate = value }

    func waitForReads(_ count: Int) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while reads < count, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func lanSharingStatusOfActiveConnectedOwner() async throws -> LANSharingStatus {
        reads += 1
        if let gate { await gate.wait() }
        return try result.get()
    }
}

final class AsyncGateFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if lock.withLock({ opened }) { return }
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { () -> Bool in
                if opened { return true }
                waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            opened = true
            let values = waiters
            waiters.removeAll()
            return values
        }
        for continuation in pending { continuation.resume() }
    }
}
final actor DeviceAdminFixture: DeviceAccessAdmin {
    let owner: HostReference
    var approved: [UUID] = []; var denied: [UUID] = []; var reclaimed: [TerminalSessionID] = []
    var status: RemoteControlStatus
    init(owner: HostReference) {
        self.owner = owner
        status = RemoteControlStatus(owner: owner, sharingEnabled: false)
    }
    func remoteControlStatus(for owner: HostReference) async throws -> RemoteControlStatus { status }
    func approveRemoteControl(_ request: ControlRequest) async throws { approved.append(request.id) }
    func denyRemoteControl(_ request: ControlRequest) async throws { denied.append(request.id) }
    func reclaimRemoteControl(_ terminal: HostedTerminalReference) async throws { reclaimed.append(terminal.terminalID) }
}
#endif
