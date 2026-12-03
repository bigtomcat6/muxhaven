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
        let owner = HostReference(hostID: UUID(), generation: UUID())
        let reader = LANSharingReaderFixture(owner: owner)
        await reader.setResult(.success(LANSharingStatus(
            interface: "en0", address: "192.0.2.10", availability: .disabled)))
        let model = DeviceAccessModel(sharing: reader, publishedOwner: { owner })
        await model.refreshSharing()
        #expect(model.sharingStatus?.interface == "en0")
        #expect(model.sharingStatus?.availability == .disabled)
        #expect(model.sharingOwner == owner)
        #expect(model.sharingProblem == nil)
        // The status surface is passive: the model performs exactly one read
        // and starts nothing else.
        #expect(await reader.reads == 1)
    }

    @Test func sharingStatusAbsenceIsReportedNotFollowedByAConnect() async throws {
        let owner = HostReference(hostID: UUID(), generation: UUID())
        let reader = LANSharingReaderFixture(owner: owner)
        await reader.setResult(.failure(DeviceAdministrationError.unavailable))
        let model = DeviceAccessModel(sharing: reader, publishedOwner: { owner })
        await model.refreshSharing()
        #expect(model.sharingStatus == nil)
        #expect(model.sharingOwner == nil)
        #expect(model.sharingProblem == Strings.lanSharingUnavailableDetail)
        #expect(await reader.reads == 1)
    }

    @Test func sharingStatusUnsupportedHostIsNamedAsUnsupported() async throws {
        let owner = HostReference(hostID: UUID(), generation: UUID())
        let reader = LANSharingReaderFixture(owner: owner)
        await reader.setResult(.failure(DeviceAdministrationError.unsupported))
        let model = DeviceAccessModel(sharing: reader, publishedOwner: { owner })
        await model.refreshSharing()
        #expect(model.sharingStatus == nil)
        #expect(model.sharingProblem == Strings.remoteUnsupported)
    }

    @Test func sharingStatusStaleOwnerClearsPreviouslyPublishedStatus() async throws {
        let owner = HostReference(hostID: UUID(), generation: UUID())
        let reader = LANSharingReaderFixture(owner: owner)
        await reader.setResult(.success(LANSharingStatus(interface: "en0", availability: .disabled)))
        let model = DeviceAccessModel(sharing: reader, publishedOwner: { owner })
        await model.refreshSharing()
        #expect(model.sharingStatus != nil)
        // A later refusal for a different/stale owner must not keep showing the
        // previous owner's sharing as current.
        await reader.setResult(.failure(RemoteControlAccessError.wrongOwner))
        await model.refreshSharing()
        #expect(model.sharingStatus == nil)
        #expect(model.sharingOwner == nil)
        #expect(model.sharingProblem == Strings.lanSharingUnavailableDetail)
    }

    /// A response arriving after the app published a different owner must not
    /// render the previous Host's sharing as current. The published owner is
    /// revalidated before the model publishes the read.
    @Test func sharingResponseSupersededByOwnerChangeNeverPublishesOldHost() async throws {
        let old = HostReference(hostID: UUID(), generation: UUID())
        let new = HostReference(hostID: UUID(), generation: UUID())
        let published = PublishedOwnerBox(old)
        let reader = LANSharingReaderFixture(owner: old)
        await reader.setResult(.success(LANSharingStatus(interface: "en0", availability: .disabled)))
        await reader.setGate(AsyncGateFixture())
        let gate = try #require(await reader.gate)
        let model = DeviceAccessModel(sharing: reader,
                                      publishedOwner: { published.value })
        let reading = Task { await model.refreshSharing() }
        await reader.waitForReads(1)
        // Selection/generation changes while the old read is in flight.
        published.value = new
        gate.open()
        await reading.value
        #expect(model.sharingStatus == nil)
        #expect(model.sharingOwner == nil)
        #expect(model.sharingProblem == Strings.lanSharingUnavailableDetail)
        #expect(await reader.reads == 1)
    }

    /// No published owner evidence means the passive read is not even sent;
    /// it never resolves, connects to or starts a Host to find out.
    @Test func sharingStatusWithoutPublishedOwnerSendsNoRead() async throws {
        let owner = HostReference(hostID: UUID(), generation: UUID())
        let reader = LANSharingReaderFixture(owner: owner)
        await reader.setResult(.success(LANSharingStatus(availability: .disabled)))
        let model = DeviceAccessModel(sharing: reader, publishedOwner: { nil })
        await model.refreshSharing()
        #expect(model.sharingStatus == nil)
        #expect(model.sharingProblem == Strings.lanSharingUnavailableDetail)
        #expect(await reader.reads == 0)
    }

    /// The existing runtime-info publication seam invalidates displayed
    /// evidence when the owner changes, without a second poller or a new read.
    @Test func publishedOwnerChangeInvalidatesDisplayedEvidence() async throws {
        let first = HostReference(hostID: UUID(), generation: UUID())
        let second = HostReference(hostID: first.hostID, generation: UUID())
        let box = PublishedOwnerBox(first)
        let reader = LANSharingReaderFixture(owner: first)
        await reader.setResult(.success(LANSharingStatus(interface: "en0", availability: .disabled)))
        let model = DeviceAccessModel(sharing: reader, publishedOwner: { box.value })
        await model.refreshSharing()
        #expect(model.sharingStatus != nil)
        model.publishedOwnerChanged(to: second)
        #expect(model.sharingStatus == nil)
        #expect(model.sharingOwner == nil)
        #expect(model.sharingProblem == Strings.lanSharingUnavailableDetail)
        #expect(await reader.reads == 1)
    }

    @Test func concurrentSharingRefreshesDoNotOverlapOrInventASecondRead() async throws {
        let owner = HostReference(hostID: UUID(), generation: UUID())
        let reader = LANSharingReaderFixture(owner: owner)
        await reader.setGate(AsyncGateFixture())
        let gate = try #require(await reader.gate)
        let model = DeviceAccessModel(sharing: reader, publishedOwner: { owner })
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

    /// The status row exists as the authenticated Host is installed, before any
    /// Settings page runs its task. Opening Settings for the first time therefore
    /// shows the row without a model mutation or a reopen.
    @Test func passiveSurfaceIsInstalledWithTheAuthenticatedHostBeforeSettings() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-passive-install-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = PreferencesStore(directory: root)
        let host = LANStatusHost(info: HostRuntimeInfo(
            buildIdentity: RuntimeBuildIdentity(version: "test", build: "1"),
            hostID: UUID(), generation: UUID(),
            deviceAccessRevision: 1, deviceAccessAdministrationRevision: 1))
        let model = AppModel(host: UnavailableTerminalHost(reason: Strings.hostAuthenticating),
                             isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test", build: "1") })
        model.installAuthenticatedComposition(host: host, preferencesStore: preferences,
                                              hostLifecycle: nil, hostUpgrades: nil)
        #expect(model.deviceAccess != nil)
        await model.refreshRuntimeInfo()
        // Refreshing the row reads the already-connected owner once; it does not
        // install the surface or ask for host selection/runtime work again.
        await model.deviceAccess?.refreshSharing()
        #expect(model.deviceAccess?.sharingStatus != nil)
    }
}

@MainActor
final class PublishedOwnerBox {
    var value: HostReference?
    init(_ value: HostReference?) { self.value = value }
}

/// Minimal current Host with the additive administration revision. Only
/// `runtimeInfo` is meaningful; every other method keeps the inert defaults.
private struct LANStatusHost: TerminalHost, LANSharingStatusReading {
    let info: HostRuntimeInfo?

    func runtimeInfo() async -> HostRuntimeInfo? { info }
    func sessions() async -> [TerminalSession] { [] }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        throw TerminalHostError.notRunning
    }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        throw TerminalHostError.unknownTerminal
    }
    func detach(_ attachmentID: UUID) async {}
    func setFocus(_ attachmentID: UUID, focused: Bool) async {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
        throw TerminalHostError.notRunning
    }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {
        throw TerminalHostError.notRunning
    }
    func terminate(_ id: TerminalSessionID) async throws { throw TerminalHostError.notRunning }
    func forget(_ id: TerminalSessionID) async throws { throw TerminalHostError.notRunning }
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { [] }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) async {}

    func lanSharingStatusOfActiveConnectedOwner() async throws -> OwnedLANSharingStatus {
        guard let info, let hostID = info.hostID,
              let generation = info.generation else {
            throw DeviceAdministrationError.unavailable
        }
        return OwnedLANSharingStatus(
            owner: HostReference(hostID: hostID, generation: generation),
            status: LANSharingStatus(interface: "en0", availability: .disabled))
    }
}

/// A read-only stand-in for the already-connected managed owner. It never
/// connects anywhere; it records how many status reads were attempted.
final actor LANSharingReaderFixture: LANSharingStatusReading {
    let owner: HostReference
    private(set) var reads = 0
    private var result: Result<LANSharingStatus, any Error> = .failure(DeviceAdministrationError.unavailable)
    private(set) var gate: AsyncGateFixture?

    init(owner: HostReference) { self.owner = owner }
    func setResult(_ value: Result<LANSharingStatus, any Error>) { result = value }
    func setGate(_ value: AsyncGateFixture?) { gate = value }

    func waitForReads(_ count: Int) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while reads < count, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func lanSharingStatusOfActiveConnectedOwner() async throws -> OwnedLANSharingStatus {
        reads += 1
        if let gate { await gate.wait() }
        return OwnedLANSharingStatus(owner: owner, status: try result.get())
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
